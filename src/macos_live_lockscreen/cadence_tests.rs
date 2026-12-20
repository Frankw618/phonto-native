//! Edit identity, duplicate detection and frame-timeline regressions.

use super::*;

// These timing fixtures use a constant source cadence; VFR duration is covered
// through the actual decoder/encoder integration fixture in media_tests.
fn tidy_cfr_plan(
    times: &[f64],
    signatures: &[super::frames::Signature],
    nominal_fps: f64,
    speed: f64,
) -> super::frames::TidyPlan {
    super::frames::tidy_plan(
        times,
        signatures,
        nominal_fps,
        speed,
        0.0..times.len() as f64 / nominal_fps,
        &super::frames::synthetic_repeat_evidence(signatures),
    )
}

#[test]
fn tidy_preserves_mixed_cadence_and_intentional_hold_positions() {
    use super::frames::{CELLS, Signature};
    let times = [0.0, 0.04, 0.08, 0.12, 1.12, 1.16, 1.20];
    let signatures: Vec<_> = (0..times.len())
        .map(|i| Signature([30 + i as u8; CELLS]))
        .collect();
    let plan = super::frames::tidy_plan(
        &times,
        &signatures,
        25.0,
        1.0,
        0.0..1.24,
        &super::frames::synthetic_repeat_evidence(&signatures),
    );
    for (&time, next) in times
        .iter()
        .zip(times.iter().skip(1).copied().chain([1.24]))
    {
        let (pts, duration) = plan.timing((time * 1_000_000.0).round() as i64).unwrap();
        assert!(
            (unsafe { pts.seconds() } - time).abs() < 1e-7,
            "motion moved from {time}"
        );
        assert!((unsafe { duration.seconds() } - (next - time)).abs() < 1e-7);
    }
    let smooth = super::frames::smooth_plan(&plan, 120);
    assert!(
        smooth
            .segment(120_000)
            .unwrap()
            .slots
            .iter()
            .all(|(_, phase)| *phase == 0.0),
        "A long intentional hold must not become slow invented motion"
    );
}

#[test]
fn tidy_preserves_subtle_local_motion_among_large_changes() {
    use super::frames::{CELLS, Signature};
    let mut signatures: Vec<_> = [20, 40, 40, 60, 80]
        .map(|level| Signature([level; CELLS]))
        .into();
    signatures[2].0[18] += 1;
    let times: Vec<_> = (0..signatures.len()).map(|i| i as f64 / 24.0).collect();
    let tidy = tidy_cfr_plan(&times, &signatures, 24.0, 1.0);
    assert_eq!(
        tidy.dropped, 0,
        "A global motion threshold must not erase a small local change"
    );
}

#[test]
fn tidy_preserves_trimmed_duplicate_holds_and_speed() {
    use super::frames::{CELLS, Signature};
    let times = [1.0, 1.1, 1.2, 1.3, 2.3, 2.4];
    let signatures = [20, 30, 30, 30, 40, 50].map(|level| Signature([level; CELLS]));
    let plan = super::frames::tidy_plan(
        &times,
        &signatures,
        10.0,
        0.5,
        1.05..2.35,
        &super::frames::synthetic_repeat_evidence(&signatures),
    );
    assert_eq!((plan.kept, plan.dropped), (3, 2));
    for (source, start, length) in [
        (1_000_000, 0.0, 0.1),
        (1_100_000, 0.1, 2.4),
        (2_300_000, 2.5, 0.1),
    ] {
        let (pts, duration) = plan.timing(source).unwrap();
        assert!((unsafe { pts.seconds() } - start).abs() < 1e-7);
        assert!((unsafe { duration.seconds() } - length).abs() < 1e-7);
    }
    assert!(plan.timing(2_400_000).is_none());
    assert!((plan.output_seconds - 2.6).abs() < 1e-9);
    let smooth = super::frames::smooth_plan(&plan, 120);
    assert_eq!(smooth.frames, 312);
    assert!(
        smooth
            .segment(1_100_000)
            .unwrap()
            .slots
            .iter()
            .all(|(_, phase)| *phase == 0.0)
    );
}

#[test]
fn near_target_average_does_not_hide_mixed_cadence() {
    use super::frames::{CELLS, Signature};
    let times = [
        0.0, 0.001, 0.012, 0.0125, 0.016, 0.021, 0.028, 0.030, 0.035, 0.039, 0.044, 0.049,
    ];
    let signatures: Vec<_> = (0..12).map(|level| Signature([level; CELLS])).collect();
    let tidy = super::frames::tidy_plan(
        &times,
        &signatures,
        236.0,
        1.0,
        0.0..12.0 / 236.0,
        &super::frames::synthetic_repeat_evidence(&signatures),
    );
    let smooth = super::frames::smooth_plan(&tidy, 240);
    assert_eq!(smooth.frames, 13);
    assert!(
        smooth
            .segment(1_000)
            .unwrap()
            .slots
            .iter()
            .any(|(_, phase)| *phase > 0.0)
    );
    assert!((unsafe { tidy.timing(1_000).unwrap().0.seconds() } - 0.001).abs() < 1e-9);
}

#[test]
fn near_target_ntsc_cadence_quantized_to_90khz_keeps_originals_and_span() {
    use super::frames::{CELLS, Signature};
    for rate in super::edit::INTERPOLATION_RATES {
        let source_rate = f64::from(rate) * 1000.0 / 1001.0;
        let count = 600;
        let source_time = |index: usize| (index as f64 / source_rate * 90_000.0).round() / 90_000.0;
        let times: Vec<_> = (0..count).map(source_time).collect();
        let signatures: Vec<_> = (0..count)
            .map(|index| Signature([(index % 128) as u8; CELLS]))
            .collect();
        let span = source_time(count);
        let tidy = super::frames::tidy_plan(
            &times,
            &signatures,
            source_rate,
            1.0,
            0.0..span,
            &vec![false; count],
        );
        let smooth = super::frames::smooth_plan(&tidy, rate);
        assert_eq!(
            smooth.synthesized_frames(),
            0,
            "90kHz quantization is not a reason to soften {source_rate} fps"
        );
        assert_eq!(smooth.frames, (span * f64::from(rate)).ceil() as usize);
        let mut all_slots = Vec::new();
        for (index, &time) in times.iter().enumerate() {
            let segment = smooth.segment((time * 1_000_000.0).round() as i64).unwrap();
            assert!(
                !segment.slots.is_empty(),
                "source frame {index} disappeared"
            );
            for &(slot, phase) in &segment.slots {
                assert_eq!(phase, 0.0);
                let grid_time = slot as f64 / f64::from(rate);
                for neighbor in [
                    index.checked_sub(1),
                    (index + 1 < count).then_some(index + 1),
                ]
                .into_iter()
                .flatten()
                {
                    assert!(
                        (grid_time - time).abs() <= (grid_time - times[neighbor]).abs() + 1e-8,
                        "grid {slot} chose frame {index} instead of closer {neighbor}"
                    );
                }
                all_slots.push(slot);
            }
        }
        assert_eq!(all_slots, (0..smooth.frames as i64).collect::<Vec<_>>());
    }
}

#[test]
fn near_target_does_not_snap_small_intervals_with_accumulating_cadence_drift() {
    use super::frames::{CELLS, Signature};
    let times: Vec<_> = (0..240)
        .map(|index| {
            let drift = index.min(240 - index) as f64 * 0.000004;
            index as f64 / 240.0 + drift
        })
        .collect();
    let signatures: Vec<_> = (0..240)
        .map(|index| Signature([(index % 128) as u8; CELLS]))
        .collect();
    let tidy = super::frames::tidy_plan(&times, &signatures, 240.0, 1.0, 0.0..1.0, &[false; 240]);
    let smooth = super::frames::smooth_plan(&tidy, 240);
    assert_eq!(smooth.frames, 240);
    assert!(
        smooth.synthesized_frames() > 0,
        "sub-tick local differences accumulated into real timing changes"
    );
    let source_pts = tidy
        .timing((times[100] * 1_000_000.0).round() as i64)
        .unwrap()
        .0;
    assert!((unsafe { source_pts.seconds() } - times[100]).abs() < 1e-8);
}

fn gentle_snap_signatures(count: usize) -> Vec<super::frames::Signature> {
    (0..count)
        .map(|index| {
            let phase = index % 24;
            super::frames::Signature([50 + phase.min(24 - phase) as u8; super::frames::CELLS])
        })
        .collect()
}

#[test]
fn upsampling_snaps_only_near_originals_with_a_strict_time_bound() {
    let count = 600;
    let rate = 240;
    let at = |index: usize| (index as f64 * 1001.0 / 120_000.0 * 90_000.0).round() / 90_000.0;
    let times: Vec<_> = (0..count).map(at).collect();
    let span = at(count);
    let tidy = super::frames::tidy_plan(
        &times,
        &gentle_snap_signatures(count),
        120_000.0 / 1001.0,
        1.0,
        0.0..span,
        &vec![false; count],
    );
    let smooth = super::frames::smooth_plan(&tidy, rate);
    let near = smooth
        .segment((times[5] * 1_000_000.0).round() as i64)
        .unwrap();
    assert!(
        near.slots.contains(&(10, 0.0)),
        "an almost-aligned original was needlessly synthesized"
    );
    let far = smooth
        .segment((times[50] * 1_000_000.0).round() as i64)
        .unwrap();
    assert!(
        !far.slots.contains(&(100, 0.0)),
        "snapping exceeded the narrow timing bound"
    );
    let mut slots = Vec::new();
    for (index, &time) in times.iter().enumerate() {
        let before = if index == 0 {
            times[1]
        } else {
            time - times[index - 1]
        };
        let after = times.get(index + 1).copied().unwrap_or(span) - time;
        let limit = (1.0 / f64::from(rate) / 16.0).min(before.min(after) / 32.0);
        for &(slot, phase) in &smooth
            .segment((time * 1_000_000.0).round() as i64)
            .unwrap()
            .slots
        {
            if phase == 0.0 {
                assert!(
                    (slot as f64 / f64::from(rate) - time).abs() <= limit + 1e-8,
                    "source {index}, slot {slot} moved beyond {limit}"
                );
            }
            slots.push(slot);
        }
    }
    assert_eq!(smooth.frames, (span * f64::from(rate)).ceil() as usize);
    assert_eq!(slots, (0..smooth.frames as i64).collect::<Vec<_>>());
}

#[test]
fn upsampling_preserves_aligned_and_slightly_quantized_originals_without_large_snaps() {
    for (fps, target, count) in [(24.0, 240, 24), (25.0, 120, 25), (300.0, 240, 300)] {
        let times: Vec<_> = (0..count).map(|index| index as f64 / fps).collect();
        let tidy = super::frames::tidy_plan(
            &times,
            &gentle_snap_signatures(count),
            fps,
            1.0,
            0.0..1.0,
            &vec![false; count],
        );
        let smooth = super::frames::smooth_plan(&tidy, target);
        let originals = times
            .iter()
            .filter(|time| {
                smooth
                    .segment((**time * 1_000_000.0).round() as i64)
                    .unwrap()
                    .slots
                    .iter()
                    .any(|(_, phase)| *phase == 0.0)
            })
            .count();
        assert_eq!(smooth.frames, target as usize);
        assert_eq!(
            originals,
            if fps == 24.0 {
                24
            } else if fps == 25.0 {
                5
            } else {
                60
            }
        );
    }
    // A 90-kHz source with bounded nonuniform one-to-four-tick changes must
    // retain its almost-aligned originals without changing its CFR grid.
    let times: Vec<_> = (0..120)
        .map(|index| {
            if index == 0 {
                0.0
            } else {
                (index as f64 * 750.0 + (index % 5) as f64 - 2.0) / 90_000.0
            }
        })
        .collect();
    let tidy = super::frames::tidy_plan(
        &times,
        &gentle_snap_signatures(120),
        120.0,
        1.0,
        0.0..1.0,
        &[false; 120],
    );
    let smooth = super::frames::smooth_plan(&tidy, 240);
    assert_eq!(smooth.frames, 240);
    for (index, time) in times.iter().enumerate() {
        assert!(
            smooth
                .segment((time * 1_000_000.0).round() as i64)
                .unwrap()
                .slots
                .contains(&(2 * index as i64, 0.0))
        );
    }
}

#[test]
fn upsampling_snap_limit_has_no_rounding_slack() {
    // 120M ticks/s is the plan's exact time base. At 120 -> 240 the two
    // permitted bounds coincide at 31,250 ticks; one extra tick must fail.
    for (offset_ticks, should_snap) in [(31_250, true), (31_251, false)] {
        let offset = f64::from(offset_ticks) / 120_000_000.0;
        let times: Vec<_> = (0..24)
            .map(|index| {
                if index == 0 {
                    0.0
                } else {
                    index as f64 / 120.0 + offset
                }
            })
            .collect();
        let tidy = super::frames::tidy_plan(
            &times,
            &gentle_snap_signatures(24),
            120.0,
            1.0,
            0.0..0.2 + offset,
            &[false; 24],
        );
        let smooth = super::frames::smooth_plan(&tidy, 240);
        assert_eq!(
            smooth
                .segment((times[5] * 1_000_000.0).round() as i64)
                .unwrap()
                .slots
                .contains(&(10, 0.0)),
            should_snap,
            "offset {offset_ticks}"
        );
    }
}

#[test]
fn original_snapping_does_not_hide_trim_offsets_or_cross_guarded_intervals() {
    let times: Vec<_> = (0..121).map(|index| index as f64 / 120.0).collect();
    let tidy = super::frames::tidy_plan(
        &times,
        &gentle_snap_signatures(121),
        120.0,
        1.0,
        0.001..1.001,
        &[false; 121],
    );
    let smooth = super::frames::smooth_plan(&tidy, 240);
    assert_eq!(smooth.frames, 240);
    assert_eq!(
        times
            .iter()
            .filter_map(|time| smooth.segment((time * 1_000_000.0).round() as i64))
            .flat_map(|segment| &segment.slots)
            .filter(|(_, phase)| *phase == 0.0)
            .count(),
        1,
        "a fixed trim offset is not small clock quantization"
    );

    let times: Vec<_> = (0..24)
        .map(|index| {
            if index == 0 {
                0.0
            } else {
                index as f64 / 24.0 + 0.0001
            }
        })
        .collect();
    let mut signatures = gentle_snap_signatures(24);
    for signature in &mut signatures[12..] {
        signature.0.fill(220);
    }
    let tidy = super::frames::tidy_plan(&times, &signatures, 24.0, 1.0, 0.0..1.0, &[false; 24]);
    let smooth = super::frames::smooth_plan(&tidy, 240);
    for index in [12, 23] {
        let slot = (times[index] * 240.0).round() as i64;
        assert!(
            !smooth
                .segment((times[index] * 1_000_000.0).round() as i64)
                .unwrap()
                .slots
                .iter()
                .any(|(output, _)| *output == slot),
            "snapping crossed a cut or loop-seam guard"
        );
        assert!(
            smooth
                .segment((times[index - 1] * 1_000_000.0).round() as i64)
                .unwrap()
                .slots
                .contains(&(slot, 0.0))
        );
    }
    let times: Vec<_> = (0..12)
        .map(|index| {
            if index == 0 {
                0.0
            } else {
                index as f64 / 24.0 + 0.0001 + if index >= 6 { 1.0 } else { 0.0 }
            }
        })
        .collect();
    let tidy = super::frames::tidy_plan(
        &times,
        &gentle_snap_signatures(12),
        24.0,
        1.0,
        0.0..1.5001,
        &[false; 12],
    );
    let smooth = super::frames::smooth_plan(&tidy, 240);
    assert_eq!(smooth.frames, 361);
    assert!(
        !smooth
            .segment((times[6] * 1_000_000.0).round() as i64)
            .unwrap()
            .slots
            .iter()
            .any(|(slot, _)| *slot == 300)
    );
    assert!(
        smooth
            .segment((times[5] * 1_000_000.0).round() as i64)
            .unwrap()
            .slots
            .contains(&(300, 0.0)),
        "a long intentional hold must reach its original transition"
    );
}

#[test]
fn regular_repeated_cadence_keeps_safe_motion_interpolation() {
    use super::frames::{CELLS, Signature};
    let times: Vec<_> = (0..48).map(|i| f64::from(i) / 120.0).collect();
    let signatures: Vec<_> = (0..12)
        .flat_map(|level| std::iter::repeat_n(Signature([level; CELLS]), 4))
        .collect();
    let tidy = super::frames::tidy_plan(
        &times,
        &signatures,
        120.0,
        1.0,
        0.0..0.4,
        &super::frames::synthetic_repeat_evidence(&signatures),
    );
    assert_eq!((tidy.kept, tidy.dropped), (12, 36));
    let smooth = super::frames::smooth_plan(&tidy, 120);
    assert_eq!((smooth.frames, smooth.synthesized_frames()), (48, 36));
    assert_eq!(
        smooth.segment(100_000).unwrap().slots,
        vec![(12, 0.0), (13, 0.25), (14, 0.5), (15, 0.75)]
    );
}

#[test]
fn smooth_plan_guards_local_fast_changes_with_bounded_neighbors() {
    use super::frames::{CELLS, COLUMNS, Signature};
    let times: Vec<_> = (0..24).map(|i| f64::from(i) / 24.0).collect();
    let mut signatures: Vec<_> = (0..24).map(|i| Signature([50 + i; CELLS])).collect();
    for signature in &mut signatures[10..] {
        for cell in &mut signature.0[8 * COLUMNS..9 * COLUMNS] {
            *cell += 24;
        }
    }
    assert!(
        signatures[9].distance(&signatures[10]) < 3.0,
        "fixture must evade a whole-frame mean threshold"
    );
    let tidy = super::frames::tidy_plan(
        &times,
        &signatures,
        24.0,
        1.0,
        0.0..1.0,
        &super::frames::synthetic_repeat_evidence(&signatures),
    );
    let smooth = super::frames::smooth_plan(&tidy, 120);
    for (index, time) in times.iter().enumerate().take(12).skip(7) {
        let pts = (time * 1_000_000.0).round() as i64;
        assert!(
            smooth
                .segment(pts)
                .unwrap()
                .slots
                .iter()
                .all(|(_, phase)| *phase == 0.0),
            "unsafe interval and its two neighbors must hold: {index}"
        );
    }
    for index in [3, 15] {
        let pts = (times[index] * 1_000_000.0).round() as i64;
        assert!(
            smooth
                .segment(pts)
                .unwrap()
                .slots
                .iter()
                .any(|(_, phase)| *phase > 0.0),
            "bounded protection must retain gentle motion: {index}"
        );
    }
}

#[test]
fn edit_identity_preserves_legacy_default_and_normalizes_equivalent_values() {
    use super::edit::{EditInput, NormalizedEdit};
    let source = install::asset_id(Path::new("/tmp/video.mp4"));
    let default = NormalizedEdit::normalize(EditInput::default(), 6.0).unwrap();
    let explicit = NormalizedEdit::normalize(
        EditInput {
            start: Some(0.0),
            end: Some(6.0),
            speed: Some(1.0),
            ..Default::default()
        },
        6.0,
    )
    .unwrap();
    assert_eq!(default, explicit);
    assert_eq!(default.variant_id(&source), source);
    let edit = NormalizedEdit::normalize(
        EditInput {
            start: Some(1.25),
            end: Some(4.75),
            speed: Some(0.5),
            ..Default::default()
        },
        6.0,
    )
    .unwrap();
    assert_eq!(edit.speed_num, 1);
    assert_eq!(edit.speed_den, 2);
    assert_eq!(edit.duration(6.0), 7.0);
    let same = NormalizedEdit::normalize(
        EditInput {
            start: Some(1.25000001),
            end: Some(4.75000001),
            speed: Some(0.50000001),
            ..Default::default()
        },
        6.0,
    )
    .unwrap();
    assert_eq!(edit.variant_id(&source), same.variant_id(&source));
    assert_ne!(edit.variant_id(&source), source);
    let faster = NormalizedEdit::normalize(
        EditInput {
            start: Some(1.25),
            end: Some(4.75),
            speed: Some(2.0),
            ..Default::default()
        },
        6.0,
    )
    .unwrap();
    assert_ne!(edit.variant_id(&source), faster.variant_id(&source));
    assert_eq!(faster.duration(6.0), 1.75);
    // Tidying frames is part of the identity: the same clip with repeats
    // removed is a separate version, and the option alone counts as an edit.
    let tidy = NormalizedEdit::normalize(
        EditInput {
            tidy_frames: true,
            ..Default::default()
        },
        6.0,
    )
    .unwrap();
    assert!(tidy.tidy);
    assert_ne!(tidy.variant_id(&source), source);
    assert_ne!(tidy.variant_id(&source), edit.variant_id(&source));
    let tidy_edited = NormalizedEdit::normalize(
        EditInput {
            output: Default::default(),
            start: Some(1.25),
            end: Some(4.75),
            speed: Some(0.5),
            tidy_frames: true,
            interpolate_fps: None,
        },
        6.0,
    )
    .unwrap();
    assert_ne!(tidy_edited.variant_id(&source), edit.variant_id(&source));
    assert_ne!(tidy_edited.variant_id(&source), tidy.variant_id(&source));
    assert!(
        EditInput {
            tidy_frames: true,
            ..Default::default()
        }
        .specified()
    );
    // Records written before the option existed deserialize as untidied.
    let legacy: NormalizedEdit =
        serde_json::from_str(r#"{"start_us":0,"end_us":null,"speed_num":1,"speed_den":1}"#)
            .unwrap();
    assert_eq!(legacy, NormalizedEdit::full());
    assert_eq!(legacy.variant_id(&source), source);
}

#[test]
fn invalid_edits_are_rejected_before_mutation() {
    use super::edit::{EditInput, NormalizedEdit};
    let f = Fixture::new();
    let before = snapshot(f._root.path());
    for edit in [
        EditInput {
            start: Some(-1.0),
            ..Default::default()
        },
        EditInput {
            start: Some(2.0),
            end: Some(2.0),
            ..Default::default()
        },
        EditInput {
            end: Some(6.000001),
            ..Default::default()
        },
        EditInput {
            speed: Some(0.0),
            ..Default::default()
        },
        EditInput {
            speed: Some(2.01),
            ..Default::default()
        },
        EditInput {
            speed: Some(f64::NAN),
            ..Default::default()
        },
        EditInput {
            start: Some(f64::INFINITY),
            ..Default::default()
        },
    ] {
        assert!(NormalizedEdit::normalize(edit, 6.0).is_err());
        for json in [false, true] {
            let options = super::api::ImportOptions {
                video: f.source.clone(),
                name: None,
                remove: false,
                dry_run: false,
                verify: false,
                edit,
                if_exists: super::api::IfExists::Replace,
                source_token: None,
                expected_variant: None,
                json,
            };
            let error = super::api::import_at(&f.paths, options, |_| Ok(fake_source_info()), false)
                .unwrap_err();
            assert_eq!(super::protocol::code(&error), "invalid_input");
            assert_eq!(
                snapshot(f._root.path()),
                before,
                "invalid edit, json={json}"
            );
        }
    }
    for speed in [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0] {
        assert!(
            NormalizedEdit::normalize(
                EditInput {
                    speed: Some(speed),
                    ..Default::default()
                },
                6.0
            )
            .is_ok()
        );
    }
}

#[test]
fn edited_variant_v1_uuids_match_fixed_compatibility_values() {
    use super::edit::{EditInput, NormalizedEdit};
    let source = "EA714DFC-D75A-588E-AAC4-F79086C50A4E";
    // Persisted library IDs must not silently change when normalization or the
    // identity implementation is refactored. Expected UUIDs are fixed v1 data.
    for (start, end, speed, expected) in [
        (
            1.25,
            Some(4.75),
            0.5,
            "8D01CF00-F969-595A-BDCD-33F13EEAE052",
        ),
        (0.0, None, 0.25, "C2974A0A-86E1-51B6-9AEA-790C44D6283B"),
        (0.5, Some(6.0), 1.25, "AB6D9033-BFFA-5DCF-9DFE-91BED4E67936"),
    ] {
        let edit = NormalizedEdit::normalize(
            EditInput {
                start: Some(start),
                end,
                speed: Some(speed),
                ..Default::default()
            },
            6.0,
        )
        .unwrap();
        assert_eq!(edit.variant_id(source), expected);
    }
}

#[test]
fn diagnosis_reports_cadence_and_duplicate_frames_for_bundled_fixtures() {
    let temp = tempfile::tempdir().unwrap();
    let motion = temp.path().join("motion.mp4");
    let duplicates = temp.path().join("duplicates.mp4");
    fs::write(
        &motion,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    fs::write(
        &duplicates,
        include_bytes!("../../tests/fixtures/media/duplicates-4s.mp4"),
    )
    .unwrap();
    let mut reported = Vec::new();
    let clean = super::frames::diagnose(&motion, &mut |fraction| reported.push(fraction)).unwrap();
    assert_eq!(clean.frames, 96);
    assert!((clean.nominal_fps - 24.0).abs() < 0.01);
    assert!((clean.duration_seconds - 4.0).abs() < 0.001);
    assert_eq!(clean.duplicate_frames, 0);
    assert!((clean.effective_fps - 24.0).abs() < 0.01, "{clean:?}");
    assert_eq!(clean.frame_durations.len(), 1, "{clean:?}");
    assert!(!clean.irregular_timing, "{clean:?}");
    assert!(!clean.recommend_tidy, "{clean:?}");
    assert!(reported.last().is_some_and(|f| (*f - 1.0).abs() < 1e-9));
    // Percentiles of consecutive-frame distance describe the motion scale;
    // the median equals the typical step used by the repeat rule.
    let p = clean.distance_percentiles;
    assert!(p.windows(2).all(|w| w[0] <= w[1]), "{p:?}");
    assert!((p[2] - clean.typical_distance).abs() < 1e-9, "{p:?}");
    let dup = super::frames::diagnose(&duplicates, &mut |_| {}).unwrap();
    // A third of the frames repeat, so the 25th percentile sits near zero
    // while the median stays at the motion step.
    assert!(
        dup.distance_percentiles[1] < 0.2 * dup.typical_distance,
        "{:?}",
        dup.distance_percentiles
    );
    assert_eq!(dup.frames, 96);
    // The lossy fixture contains 32 visually repeated signatures, but only
    // six decoded Y+UV images are identical. Near repeats must survive.
    assert_eq!(dup.duplicate_frames, 6, "{dup:?}");
    assert!((dup.effective_fps - 22.5).abs() < 0.01, "{dup:?}");
    assert!(dup.recommend_tidy, "{dup:?}");
    // Neither fixture is an HEVC wallpaper, so no temporal-layer report is attached.
    assert!(clean.temporal_layers.is_none() && dup.temporal_layers.is_none());
    // A static scene must not be mistaken for a duplicated one: the distance
    // scale adapts to the clip, so nearly identical consecutive frames in a
    // clip with no motion at all are left alone.
    assert_eq!(
        fs::read(&motion).unwrap().len(),
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4").len()
    );
}

#[test]
fn diagnose_command_emits_a_validated_report_for_the_duplicate_fixture() {
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("duplicates.mp4");
    fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/duplicates-4s.mp4"),
    )
    .unwrap();
    let (reporter, bytes) = json_reporter();
    super::api::diagnose_at(&input, &reporter).unwrap();
    let lines = json_lines(&bytes);
    assert!(
        lines
            .iter()
            .any(|line| line["type"] == "progress" && line["stage"] == "analyzing"),
        "{lines:?}"
    );
    let result = lines.last().unwrap();
    super::protocol::validate_wire_value(result).unwrap();
    assert_eq!(result["command"], "diagnose");
    assert_eq!(result["frames"], 96);
    assert_eq!(result["duplicate_frames"], 6);
    assert_eq!(result["recommend_tidy"], true);
    assert!(result["temporal_layers"].is_null());
    assert_eq!(result["frame_durations"].as_array().unwrap().len(), 1);
}

#[test]
fn tidy_plan_merges_repeats_without_redistributing_motion() {
    use super::frames::{CELLS, Signature};
    use objc2_core_media::CMTime;
    // Twelve frames at 24 fps where frames 3, 7 and 11 repeat their predecessor.
    let mut signatures = Vec::new();
    let mut times = Vec::new();
    let mut level = 0u8;
    for index in 0..12 {
        if ![3, 7, 11].contains(&index) {
            level = level.wrapping_add(20);
        }
        signatures.push(Signature([level; CELLS]));
        times.push(index as f64 / 24.0);
    }
    let plan = tidy_cfr_plan(&times, &signatures, 24.0, 1.0);
    assert_eq!((plan.kept, plan.dropped), (9, 3));
    // The twelve source frames cover 0.5 s; nine kept frames make an exact 18 fps.
    assert!((plan.output_fps - 18.0).abs() < 1e-9, "{}", plan.output_fps);
    assert!(
        (plan.output_seconds - 0.5).abs() < 1e-9,
        "{}",
        plan.output_seconds
    );
    let micros = |index: usize| (index as f64 / 24.0 * 1_000_000.0).round() as i64;
    assert!(
        plan.timing(micros(3)).is_none(),
        "dropped frames get no slot"
    );
    let (pts, duration) = plan
        .timing(micros(4))
        .expect("frame 4 is the fourth kept frame");
    assert_eq!(unsafe { pts.compare(CMTime::new(4, 24)) }, 0);
    assert_eq!(unsafe { duration.compare(CMTime::new(1, 24)) }, 0);
    let (last, _) = plan.timing(micros(10)).unwrap();
    assert_eq!(unsafe { last.compare(CMTime::new(10, 24)) }, 0);
    // Speed scales the original timeline and its average rate together.
    let fast = tidy_cfr_plan(&times, &signatures, 24.0, 2.0);
    assert!((fast.output_fps - 36.0).abs() < 1e-9, "{}", fast.output_fps);
    // A noninteger average does not change the retained source positions.
    let times25: Vec<f64> = (0..12).map(|index| index as f64 / 25.0).collect();
    let odd = tidy_cfr_plan(&times25, &signatures, 25.0, 1.0);
    assert!((odd.output_fps - 18.75).abs() < 1e-9, "{}", odd.output_fps);
    let micros25 = |index: usize| (index as f64 / 25.0 * 1_000_000.0).round() as i64;
    let (pts, _) = odd.timing(micros25(10)).unwrap();
    assert_eq!(unsafe { pts.compare(CMTime::new(10, 25)) }, 0);
    // A clip without measurable motion keeps every frame.
    let still: Vec<Signature> = (0..12).map(|_| Signature([7; CELLS])).collect();
    let plan = tidy_cfr_plan(&times, &still, 24.0, 1.0);
    assert_eq!((plan.kept, plan.dropped), (12, 0));
    assert!((plan.output_fps - 24.0).abs() < 1e-9);
}

#[test]
fn tidy_transcode_drops_only_verified_repeats_and_preserves_pts() {
    use super::edit::{EditInput, NormalizedEdit};
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("duplicates.mp4");
    fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/duplicates-4s.mp4"),
    )
    .unwrap();
    let output = temp.path().join("tidy.mov");
    let info = super::source::probe(&input).unwrap();
    let original = super::frames::sample(&input, &mut |_| {}).unwrap();
    let expected_times: Vec<_> = original
        .times
        .iter()
        .zip(&original.exact_repeats)
        .filter(|(_, repeat)| !**repeat)
        .map(|(time, _)| *time)
        .collect();
    let edit = NormalizedEdit::normalize(
        EditInput {
            tidy_frames: true,
            ..Default::default()
        },
        info.duration_seconds,
    )
    .unwrap();
    assert!(edit.tidy);
    let report = super::transcode::transcode_edited(&input, &output, edit, &|_| {}).unwrap();
    assert_eq!(report.frames, 90, "{report:?}");
    let tidy = report.tidy.expect("tidy outcome");
    assert_eq!(tidy.dropped_frames, 6);
    assert!((tidy.output_fps - 22.5).abs() < 1e-9, "{tidy:?}");
    media::verify_mov(&output).unwrap();
    let written = super::frames::diagnose(&output, &mut |_| {}).unwrap();
    assert_eq!(written.frames, 90, "{written:?}");
    assert_eq!(written.duplicate_frames, 0, "{written:?}");
    assert!(written.irregular_timing, "{written:?}");
    assert!((written.duration_seconds - 4.0).abs() < 0.01, "{written:?}");
    assert!((written.effective_fps - 22.5).abs() < 0.05, "{written:?}");
    let actual = super::frames::sample(&output, &mut |_| {}).unwrap();
    assert_eq!(actual.times.len(), expected_times.len());
    for (actual, expected) in actual.times.iter().zip(expected_times) {
        assert!(
            (actual - expected).abs() < 1e-6,
            "retained source motion moved: {actual} vs {expected}"
        );
    }
}

#[test]
fn interpolator_makes_a_frame_between_two_decoded_frames() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    use super::frames::Signature;
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("motion.mp4");
    fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    let super::source::VideoInput {
        reader,
        track_output,
        info,
    } = super::source::open_input_as(&input, objc2_core_video::kCVPixelFormatType_64RGBAHalf)
        .unwrap();
    assert!(unsafe { reader.startReading() });
    let mut decoded = Vec::new();
    for _ in 0..7 {
        let sample = unsafe { track_output.copyNextSampleBuffer() }.expect("decoded frame");
        decoded.push(unsafe { sample.image_buffer() }.expect("pixel buffer"));
    }
    let (first, last) = (&decoded[0], &decoded[6]);
    let before = Signature::from_pixel_buffer(first).unwrap();
    let after = Signature::from_pixel_buffer(last).unwrap();
    let gap = before.distance(&after);
    assert!(
        gap > 1.0,
        "fixture frames a quarter second apart must differ: {gap}"
    );

    let interpolator =
        super::interpolate::Interpolator::new(info.width, info.height, &info.quality).unwrap();
    let phases = [0.02, 0.25, 0.5, 0.75, 0.98];
    let frames = interpolator.between(first, last, &phases).unwrap();
    assert_eq!(frames.len(), phases.len());
    let signatures: Vec<Signature> = frames
        .iter()
        .map(|frame| Signature::from_pixel_buffer(frame).unwrap())
        .collect();
    // The near-edge phases reproduce the source pictures.
    let edge_start = signatures[0].distance(&before);
    let edge_end = signatures[4].distance(&after);
    assert!(
        edge_start < 0.25 * gap && edge_end < 0.25 * gap,
        "edge phases do not match their sources: {edge_start} / {edge_end} vs gap {gap}"
    );
    // Each later phase is farther from the first source and nearer the last.
    for pair in signatures.windows(2) {
        assert!(
            pair[1].distance(&before) > pair[0].distance(&before)
                && pair[1].distance(&after) < pair[0].distance(&after),
            "phase order is not monotonic"
        );
    }
    let middle = &signatures[2];
    assert!(
        middle.distance(&before) < 0.8 * gap && middle.distance(&after) < 0.8 * gap,
        "the half-way frame is not between its sources: {} / {} vs {gap}",
        middle.distance(&before),
        middle.distance(&after)
    );
}

#[test]
fn interpolated_edits_imply_tidying_and_get_their_own_identity() {
    use super::edit::{EditInput, NormalizedEdit};
    let source = "0F9D4F6B-2C7B-4D2C-9C1B-1F0B5B8E2A11";
    let with = |interpolate_fps: Option<i32>, tidy_frames: bool| {
        NormalizedEdit::normalize(
            EditInput {
                interpolate_fps,
                tidy_frames,
                ..Default::default()
            },
            10.0,
        )
    };
    let plain = with(None, false).unwrap();
    let tidy = with(None, true).unwrap();
    let smooth = with(Some(240), false).unwrap();
    assert!(smooth.tidy, "interpolation builds on tidied frames");
    assert_eq!(smooth.interpolate_fps, Some(240));
    assert_eq!(with(Some(240), true).unwrap(), smooth);
    let ids = [
        plain.variant_id(source),
        tidy.variant_id(source),
        smooth.variant_id(source),
        with(Some(120), false).unwrap().variant_id(source),
        with(Some(60), false).unwrap().variant_id(source),
    ];
    for (i, a) in ids.iter().enumerate() {
        for b in &ids[i + 1..] {
            assert_ne!(a, b);
        }
    }
    assert!(
        EditInput {
            interpolate_fps: Some(120),
            ..Default::default()
        }
        .specified()
    );
    for rate in [0, 30, 59, 61, 100, 241, -120] {
        assert!(with(Some(rate), false).is_err(), "{rate}");
    }
    // Records written before the option existed deserialize without it.
    let old: NormalizedEdit =
        serde_json::from_str(r#"{"start_us":0,"end_us":null,"speed_num":1,"speed_den":1}"#)
            .unwrap();
    assert_eq!(old.interpolate_fps, None);
    assert_eq!(old, plain);
}

#[test]
fn smooth_plan_places_source_frames_on_the_grid_and_fills_between_them() {
    use super::frames::{CELLS, Signature};
    use objc2_core_media::CMTime;
    let ramp = |count: usize, repeats: &[usize]| {
        let mut signatures = Vec::new();
        let mut level = 0u8;
        for index in 0..count {
            if !repeats.contains(&index) {
                level = level.wrapping_add(1);
            }
            signatures.push(Signature([level; CELLS]));
        }
        signatures
    };
    // Twelve distinct frames at 24 fps: every fifth 120 fps slot is a source frame.
    let times: Vec<f64> = (0..12).map(|index| index as f64 / 24.0).collect();
    let tidy = tidy_cfr_plan(&times, &ramp(12, &[]), 24.0, 1.0);
    let plan = super::frames::smooth_plan(&tidy, 120);
    assert_eq!(plan.rate, 120);
    assert_eq!(
        plan.frames, 60,
        "twelve segments of five: the tail interpolates back to the first frame"
    );
    let micros = |index: usize| (index as f64 / 24.0 * 1_000_000.0).round() as i64;
    let segment = plan.segment(micros(3)).expect("kept frame");
    let phases: Vec<(i64, f32)> = segment.slots.clone();
    assert_eq!(phases.len(), 5);
    assert_eq!(phases[0], (15, 0.0));
    for (slot, expected) in phases[1..].iter().zip([0.2f32, 0.4, 0.6, 0.8]) {
        assert!((slot.1 - expected).abs() < 1e-6, "{phases:?}");
    }
    assert_eq!(phases[4].0, 19);
    let tail = &plan.segment(micros(11)).unwrap().slots;
    assert_eq!(tail.len(), 5, "{tail:?}");
    assert_eq!(tail[0], (55, 0.0));
    assert!(
        (tail[4].1 - 0.8).abs() < 1e-6 && tail[4].0 == 59,
        "{tail:?}"
    );
    let (pts, duration) = plan.timing(17);
    assert_eq!(unsafe { pts.compare(CMTime::new(17, 120)) }, 0);
    assert_eq!(unsafe { duration.compare(CMTime::new(1, 120)) }, 0);
    // Dropped repeats have no segment; the kept frames still cover the grid.
    let tidy = tidy_cfr_plan(&times, &ramp(12, &[3, 7, 11]), 24.0, 1.0);
    assert_eq!((tidy.kept, tidy.dropped), (9, 3));
    let plan = super::frames::smooth_plan(&tidy, 120);
    assert!(plan.segment(micros(3)).is_none());
    assert_eq!(
        plan.frames, 60,
        "nine 18 fps intervals cover the full half second at 120 fps"
    );
    let total: usize = (0..12)
        .filter_map(|index| plan.segment(micros(index)))
        .map(|segment| segment.slots.len())
        .sum();
    assert_eq!(total, 60);
    // A rate that does not divide evenly leaves most source frames off the grid.
    let times25: Vec<f64> = (0..12).map(|index| index as f64 / 25.0).collect();
    let tidy = tidy_cfr_plan(&times25, &ramp(12, &[]), 25.0, 1.0);
    let plan = super::frames::smooth_plan(&tidy, 120);
    assert_eq!(plan.frames, 58, "0.48 s at 120 fps");
    let micros25 = |index: usize| (index as f64 / 25.0 * 1_000_000.0).round() as i64;
    let slots = &plan.segment(micros25(1)).unwrap().slots;
    assert_eq!(slots.len(), 5, "{slots:?}");
    assert_eq!(slots[0].0, 5);
    assert!(slots[0].1 > 0.04 && slots[0].1 < 0.043, "{slots:?}");
    assert_eq!(plan.segment(micros25(5)).unwrap().slots[0], (24, 0.0));
    let tail = &plan.segment(micros25(11)).unwrap().slots;
    assert_eq!(
        tail.iter().map(|(index, _)| *index).collect::<Vec<_>>(),
        vec![53, 54, 55, 56, 57],
        "{tail:?}"
    );
    assert!(
        tail.iter().all(|(_, phase)| *phase > 0.0 && *phase < 1.0),
        "{tail:?}"
    );
}

#[test]
fn interpolated_transcode_writes_the_target_cadence() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    use super::edit::{EditInput, NormalizedEdit};
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("motion.mp4");
    fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    for rate in super::edit::INTERPOLATION_RATES {
        // The output covers the full 4 s: the tail interpolates back to frame 0.
        let expected_frames = (96 * rate / 24) as usize;
        let output = temp.path().join(format!("smooth-{rate}.mov"));
        let info = super::source::probe(&input).unwrap();
        let source_frames = super::frames::sample(&input, &mut |_| {}).unwrap();
        let timing = super::frames::tidy_plan(
            &source_frames.times,
            &source_frames.signatures,
            info.nominal_fps,
            1.0,
            0.0..info.duration_seconds,
            &source_frames.exact_repeats,
        );
        let expected_synthesized = super::frames::smooth_plan(&timing, rate).synthesized_frames();
        assert!(
            expected_synthesized > 0 && expected_synthesized < expected_frames - 96,
            "fixture must exercise both safe synthesis and protected intervals"
        );
        let edit = NormalizedEdit::normalize(
            EditInput {
                interpolate_fps: Some(rate),
                ..Default::default()
            },
            info.duration_seconds,
        )
        .unwrap();
        let report = super::transcode::transcode_edited(&input, &output, edit, &|_| {}).unwrap();
        // Include every target-grid slot through the final source frame.
        assert_eq!(report.frames, expected_frames, "{report:?}");
        let tidy = report.tidy.expect("tidy outcome");
        assert_eq!(tidy.dropped_frames, 0);
        assert_eq!(tidy.interpolated_fps, Some(rate));
        // Unsafe intervals intentionally repeat originals on the same grid.
        assert_eq!(
            tidy.synthesized_frames,
            Some(expected_synthesized),
            "{tidy:?}"
        );
        assert!((tidy.output_fps - f64::from(rate)).abs() < 1e-9, "{tidy:?}");
        assert!(
            (tidy.output_seconds - expected_frames as f64 / f64::from(rate)).abs() < 1e-6,
            "{tidy:?}"
        );
        media::verify_mov(&output).unwrap();
        let written = super::frames::diagnose(&output, &mut |_| {}).unwrap();
        assert_eq!(written.frames, expected_frames, "{written:?}");
        assert!(!written.irregular_timing, "{written:?}");
        assert!(
            (written.duration_seconds - expected_frames as f64 / f64::from(rate)).abs() < 0.01,
            "{written:?}"
        );
        let output_frames = super::frames::sample(&output, &mut |_| {}).unwrap();
        for (index, time) in output_frames.times.iter().enumerate() {
            assert!((time - index as f64 / f64::from(rate)).abs() < 1e-6);
        }
    }
}

#[test]
fn smooth_plan_plays_near_target_rates_as_is_and_decimates_exact_multiples() {
    use super::frames::{CELLS, Signature};
    let ramp = |count: usize| -> Vec<Signature> {
        (0..count)
            .map(|index| Signature([index as u8; CELLS]))
            .collect()
    };
    // Uniform 236 fps snaps to originals at 240 without shortening the
    // selection; the final fractional slot holds the last original.
    let times: Vec<f64> = (0..12).map(|index| index as f64 / 236.0).collect();
    let tidy = tidy_cfr_plan(&times, &ramp(12), 236.0, 1.0);
    assert!(
        (tidy.output_fps - 236.0).abs() < 1e-9,
        "{}",
        tidy.output_fps
    );
    let plan = super::frames::smooth_plan(&tidy, 240);
    assert_eq!(plan.frames, 13);
    for (k, &time) in times.iter().enumerate() {
        let micros = (time * 1_000_000.0).round() as i64;
        assert_eq!(
            plan.segment(micros).unwrap().slots,
            if k == 11 {
                vec![(11, 0.0), (12, 0.0)]
            } else {
                vec![(k as i64, 0.0)]
            },
            "frame {k}"
        );
    }
    // 230 fps is 4% off and still gets interpolated onto the grid.
    let times230: Vec<f64> = (0..12).map(|index| index as f64 / 230.0).collect();
    let tidy = tidy_cfr_plan(&times230, &ramp(12), 230.0, 1.0);
    let plan = super::frames::smooth_plan(&tidy, 240);
    let synthesized: usize = times230
        .iter()
        .filter_map(|time| plan.segment((time * 1_000_000.0).round() as i64))
        .flat_map(|segment| segment.slots.iter())
        .filter(|(_, phase)| *phase > 0.0)
        .count();
    assert!(synthesized > 0, "{}", plan.frames);
    // A 240 fps source targeted at 120 keeps every other original frame.
    let times240: Vec<f64> = (0..12).map(|index| index as f64 / 240.0).collect();
    let tidy = tidy_cfr_plan(&times240, &ramp(12), 240.0, 1.0);
    let plan = super::frames::smooth_plan(&tidy, 120);
    assert_eq!(plan.frames, 6);
    for (k, &time) in times240.iter().enumerate() {
        let slots = &plan
            .segment((time * 1_000_000.0).round() as i64)
            .unwrap()
            .slots;
        if k % 2 == 0 {
            assert_eq!(slots, &vec![(k as i64 / 2, 0.0)], "frame {k}");
        } else {
            assert!(slots.is_empty(), "frame {k}: {slots:?}");
        }
    }
}

#[test]
fn smooth_plan_phases_stay_strictly_inside_the_unit_interval() {
    use super::frames::{CELLS, Signature};
    let ramp = |count: usize| -> Vec<Signature> {
        (0..count)
            .map(|index| Signature([index as u8; CELLS]))
            .collect()
    };
    // Low tidy rates put dozens of slots into one segment; the processor
    // rejects any phase outside the open unit interval, so none may round out.
    for (fps, rate) in [
        (5.0, 240),
        (6.0, 240),
        (7.0, 120),
        (29.97, 240),
        (59.94, 120),
    ] {
        let times: Vec<f64> = (0..8).map(|index| index as f64 / fps).collect();
        let tidy = tidy_cfr_plan(&times, &ramp(8), fps, 1.0);
        let plan = super::frames::smooth_plan(&tidy, rate);
        for time in &times {
            let Some(segment) = plan.segment((time * 1_000_000.0).round() as i64) else {
                continue;
            };
            for (_, phase) in &segment.slots {
                assert!(
                    *phase == 0.0 || (*phase > 0.0 && *phase < 1.0),
                    "{fps}->{rate}: phase {phase}"
                );
            }
        }
    }
    assert!(super::frames::unit_phase(1.0 - 1e-12) < 1.0);
    assert!(super::frames::unit_phase(1e-12) > 0.0);
    assert_eq!(super::frames::unit_phase(0.5), 0.5);
}

#[test]
fn smooth_plan_counts_the_frames_it_synthesizes() {
    use super::frames::{CELLS, Signature};
    let ramp = |count: usize| -> Vec<Signature> {
        (0..count)
            .map(|index| Signature([index as u8; CELLS]))
            .collect()
    };
    let at = |fps: f64| -> Vec<f64> { (0..12).map(|index| index as f64 / fps).collect() };
    let tidy = tidy_cfr_plan(&at(24.0), &ramp(12), 24.0, 1.0);
    let plan = super::frames::smooth_plan(&tidy, 120);
    assert_eq!((plan.frames, plan.synthesized_frames()), (60, 48));
    let tidy = tidy_cfr_plan(&at(236.0), &ramp(12), 236.0, 1.0);
    assert_eq!(
        super::frames::smooth_plan(&tidy, 240).synthesized_frames(),
        0
    );
    let tidy = tidy_cfr_plan(&at(240.0), &ramp(12), 240.0, 1.0);
    assert_eq!(
        super::frames::smooth_plan(&tidy, 120).synthesized_frames(),
        0
    );
}

#[test]
fn near_target_interpolation_keeps_originals_without_synthesizing() {
    use super::edit::NormalizedEdit;
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("motion.mp4");
    fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    let output = temp.path().join("as-is.mov");
    // The CLI only offers 60/120/240. The pipeline accepts any target, so
    // a 24 fps source "interpolated" to 24 exercises the no-synthesis path.
    let edit = NormalizedEdit {
        tidy: true,
        interpolate_fps: Some(24),
        ..NormalizedEdit::full()
    };
    let report = super::transcode::transcode_edited(&input, &output, edit, &|_| {}).unwrap();
    assert_eq!(report.frames, 96, "{report:?}");
    let tidy = report.tidy.expect("tidy outcome");
    assert_eq!(tidy.interpolated_fps, Some(24));
    assert_eq!(tidy.synthesized_frames, Some(0));
    assert!((tidy.output_fps - 24.0).abs() < 1e-9, "{tidy:?}");
    media::verify_mov(&output).unwrap();
    let written = super::frames::diagnose(&output, &mut |_| {}).unwrap();
    assert_eq!(written.frames, 96, "{written:?}");
    assert!(!written.irregular_timing, "{written:?}");
    assert!((written.effective_fps - 24.0).abs() < 0.05, "{written:?}");
}

#[test]
fn interpolation_holds_original_frames_across_large_scene_changes() {
    use super::frames::{CELLS, Signature};
    let times = [0.0, 0.25, 0.5, 0.75];
    let signatures = [
        Signature([20; CELLS]),
        Signature([20; CELLS]),
        Signature([220; CELLS]),
        Signature([220; CELLS]),
    ];
    let tidy = super::frames::tidy_plan(
        &times,
        &signatures,
        4.0,
        1.0,
        0.0..1.0,
        &super::frames::synthetic_repeat_evidence(&signatures),
    );
    let smooth = super::frames::smooth_plan(&tidy, 120);
    assert_eq!(smooth.frames, 120);
    assert!(
        smooth
            .segment(250_000)
            .unwrap()
            .slots
            .iter()
            .all(|(_, phase)| *phase == 0.0),
        "A hard cut must not create motion-interpolated frames between unrelated pictures"
    );
}

#[test]
fn interpolation_preserves_normal_motion_but_holds_fast_regional_changes() {
    use super::frames::{CELLS, COLUMNS, Signature};
    let times: Vec<f64> = (0..12).map(|i| f64::from(i) / 12.0).collect();
    let gentle: Vec<_> = (0..12).map(|i| Signature([50 + i; CELLS])).collect();
    let tidy = super::frames::tidy_plan(
        &times,
        &gentle,
        12.0,
        1.0,
        0.0..1.0,
        &super::frames::synthetic_repeat_evidence(&gentle),
    );
    assert!(
        super::frames::smooth_plan(&tidy, 120)
            .segment(333_333)
            .unwrap()
            .slots
            .iter()
            .any(|(_, phase)| *phase > 0.0)
    );
    let mut abrupt = gentle;
    for signature in &mut abrupt[6..] {
        signature.0[10 * COLUMNS..13 * COLUMNS].fill(180);
    }
    let tidy = super::frames::tidy_plan(
        &times,
        &abrupt,
        12.0,
        1.0,
        0.0..1.0,
        &super::frames::synthetic_repeat_evidence(&abrupt),
    );
    let smooth = super::frames::smooth_plan(&tidy, 120);
    assert!(
        smooth
            .segment(416_667)
            .unwrap()
            .slots
            .iter()
            .all(|(_, phase)| *phase == 0.0),
        "Large local occlusion must preserve originals without stretching the rest of the image"
    );
}

#[test]
fn localized_flash_is_held_but_sparse_opposite_motion_keeps_interpolation() {
    use super::frames::{CELLS, COLUMNS, Signature};
    let dark = Signature([40; CELLS]);
    let mut bright = dark.clone();
    let mut sparse = dark.clone();
    let mut mixed = Signature([140; CELLS]);
    let middle = mixed.clone();
    for y in 5..7 {
        for x in 6..9 {
            bright.0[y * COLUMNS + x] = 200;
            sparse.0[y * COLUMNS + x * 2] = 200;
            mixed.0[y * COLUMNS + x] = if (x + y) % 2 == 0 { 30 } else { 250 };
        }
    }
    assert!(dark.interpolation_risky(&bright));
    assert!(bright.interpolation_risky(&dark));
    assert!(!dark.interpolation_risky(&sparse));
    assert!(!middle.interpolation_risky(&mixed));
    let mut moving = dark.clone();
    for y in 5..7 {
        for x in 9..12 {
            moving.0[y * COLUMNS + x] = 200;
        }
    }
    assert!(!moving.interpolation_risky(&bright));
    assert!(!bright.interpolation_risky(&moving));
    let times: Vec<_> = (0..24).map(|n| f64::from(n) / 24.).collect();
    let mut scene = vec![dark; 24];
    for s in &mut scene[12..] {
        *s = bright.clone();
    }
    let tidy = super::frames::tidy_plan(&times, &scene, 24., 1., 0.0..1., &[false; 24]);
    let smooth = super::frames::smooth_plan(&tidy, 240);
    assert!(!smooth.needs_seam_reference());
    assert_eq!(smooth.synthesized_frames(), 22 * 9);
    assert_eq!(smooth.frames, 240);
    assert_eq!(
        smooth
            .segment(458333)
            .unwrap()
            .slots
            .iter()
            .filter(|(_, p)| *p > 0.)
            .count(),
        0
    );
    assert!(
        smooth
            .segment(250000)
            .unwrap()
            .slots
            .iter()
            .any(|(_, p)| *p > 0.)
    );
}
