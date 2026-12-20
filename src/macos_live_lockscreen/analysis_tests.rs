use super::*;

fn periodic(times: &[f64], period: f64) -> Vec<Signature> {
    times
        .iter()
        .map(|&time| {
            Signature(std::array::from_fn(|index| {
                let phase =
                    std::f64::consts::TAU * (time / period + index as f64 / frames::CELLS as f64);
                (127.0 + 80.0 * phase.sin()).round() as u8
            }))
        })
        .collect()
}
fn regular(count: usize, rate: f64) -> Vec<f64> {
    (0..count).map(|index| index as f64 / rate).collect()
}
fn run(
    times: &[f64],
    signatures: &[Signature],
    edit: NormalizedEdit,
    start: f64,
    end: f64,
    min: f64,
    max: f64,
) -> (Vec<LoopCandidate>, Option<LoopEmptyReason>) {
    search(times, signatures, 24.0, edit, start, end, min, max, &|_| {}).unwrap()
}

#[test]
fn periodic_source_finds_half_open_two_second_ranges() {
    let times = regular(144, 24.0);
    let signatures = periodic(&times, 2.0);
    let (result, reason) = run(
        &times,
        &signatures,
        NormalizedEdit::full(),
        0.0,
        6.0,
        1.5,
        3.5,
    );
    assert_eq!(reason, None);
    assert!(!result.is_empty() && result.len() <= 3, "{result:?}");
    for candidate in &result {
        assert!(
            (candidate.end_seconds - candidate.start_seconds - 2.0).abs() < 1e-8,
            "{candidate:?}"
        );
        assert_eq!(candidate.frames, 48);
        assert!(candidate.score >= MIN_SCORE);
    }
    for (index, a) in result.iter().enumerate() {
        for b in &result[index + 1..] {
            assert!(
                (a.start_seconds - b.start_seconds).abs() >= NMS_SECONDS
                    || (a.end_seconds - b.end_seconds).abs() >= NMS_SECONDS
            );
        }
    }
}

fn high_rate_periodic_samples() -> (Vec<f64>, Vec<Signature>) {
    let times = regular(864, 144.0);
    // A smooth global luminance cycle keeps this test about timestamp coverage,
    // independent of spatial quantization in the output-boundary heuristic.
    let signatures = times
        .iter()
        .map(|time| {
            let luma = (128.0 + 45.0 * (std::f64::consts::PI * time).sin()).round() as u8;
            Signature([luma; frames::CELLS])
        })
        .collect();
    (times, signatures)
}

#[test]
fn high_rate_endpoint_between_coarse_samples_survives_default_minimum() {
    let (times, signatures) = high_rate_periodic_samples();
    let (result, reason) = search(
        &times,
        &signatures,
        144.0,
        NormalizedEdit::full(),
        0.0,
        2.0,
        2.0,
        30.0,
        &|_| {},
    )
    .unwrap();
    assert_eq!(reason, None, "{result:?}");
    assert_eq!(result.len(), 1, "{result:?}");
    assert_eq!(
        (
            result[0].start_seconds,
            result[0].end_seconds,
            result[0].frames
        ),
        (0.0, 2.0, 288)
    );
}

#[test]
fn high_rate_exact_length_bounds_are_enforced_after_refinement() {
    let (times, signatures) = high_rate_periodic_samples();
    let (result, reason) = search(
        &times,
        &signatures,
        144.0,
        NormalizedEdit::full(),
        0.0,
        6.0,
        2.0,
        2.0,
        &|_| {},
    )
    .unwrap();
    assert_eq!(reason, None, "{result:?}");
    assert!(!result.is_empty(), "{result:?}");
    for candidate in result {
        assert!(
            (candidate.end_seconds - candidate.start_seconds - 2.0).abs() < 1e-9,
            "{candidate:?}"
        );
        assert!(candidate.start_seconds >= 0.0 && candidate.end_seconds <= 6.0);
        assert_eq!(candidate.frames, 288);
    }
}

#[test]
fn static_and_non_repeating_sequences_return_explicit_reasons() {
    let times = regular(144, 24.0);
    let signatures = vec![Signature([90; frames::CELLS]); times.len()];
    assert_eq!(
        run(
            &times,
            &signatures,
            NormalizedEdit::full(),
            0.0,
            6.0,
            2.0,
            4.0
        ),
        (vec![], Some(LoopEmptyReason::Static))
    );
    let signatures: Vec<_> = (0..144)
        .map(|index| Signature([index as u8; frames::CELLS]))
        .collect();
    assert_eq!(
        run(
            &times,
            &signatures,
            NormalizedEdit::full(),
            0.0,
            6.0,
            2.0,
            4.0
        ),
        (vec![], Some(LoopEmptyReason::NoMatch))
    );
}

#[test]
fn repeated_frames_can_be_tidied_without_losing_loop_boundaries() {
    let times = regular(288, 48.0);
    // One duplicate per three input frames, below the existing tidy detector's
    // median-motion limit. Do not invent a different duplicate policy here.
    let source_times: Vec<_> = (0..288)
        .map(|index| (index - (index + 1) / 3) as f64 / 32.0)
        .collect();
    let signatures = periodic(&source_times, 2.0);
    let edit = NormalizedEdit {
        tidy: true,
        ..NormalizedEdit::full()
    };
    let (result, reason) = run(&times, &signatures, edit, 0.0, 6.0, 1.5, 3.5);
    assert_eq!(reason, None, "{result:?}");
    assert!(result.iter().all(|candidate| {
        (candidate.end_seconds - candidate.start_seconds - 2.0).abs() < 1.0 / 24.0
    }));
}

#[test]
fn vfr_and_offset_window_use_real_pts() {
    let times: Vec<_> = (0..144)
        .map(|index| {
            // The phase offset repeats once per 2-second period. Nominal fps must
            // not be used to turn these real PTS into candidate coordinates.
            let jitter = if index % 2 == 0 { 0.0 } else { 0.009 };
            7.0 + index as f64 / 24.0 + jitter
        })
        .collect();
    let signatures = periodic(&times, 2.0);
    let edit = NormalizedEdit {
        speed_num: 2,
        ..NormalizedEdit::full()
    };
    let (result, reason) = run(&times, &signatures, edit, 7.5, 12.0, 1.5, 3.5);
    assert_eq!(reason, None, "{result:?}");
    for candidate in result {
        assert!(candidate.start_seconds >= 7.5 && candidate.end_seconds <= 12.0);
        assert!(times.contains(&candidate.start_seconds) && times.contains(&candidate.end_seconds));
        assert!((candidate.end_seconds - candidate.start_seconds - 2.0).abs() < 1e-8);
    }
}

#[test]
fn candidate_can_end_exactly_at_the_selected_window_boundary() {
    let times = regular(144, 24.0);
    let signatures = periodic(&times, 2.0);
    let (result, reason) = run(
        &times,
        &signatures,
        NormalizedEdit::full(),
        1.0,
        3.0,
        2.0,
        2.0,
    );
    assert_eq!(reason, None);
    assert_eq!(result.len(), 1);
    assert_eq!((result[0].start_seconds, result[0].end_seconds), (1.0, 3.0));
}

#[test]
fn interpolation_keeps_a_periodic_source_loopable() {
    // The smooth output's tail interpolates back to the first kept frame, so
    // a seam that is clean in the source stays clean after interpolation and
    // the same candidates are offered with or without it.
    let times = regular(144, 24.0);
    let signatures = periodic(&times, 2.0);
    let typical = signatures[0].distance(&signatures[1]) * 24.0 / COARSE_HZ;
    assert!(full_cost(&times, &signatures, 0, 48) < 1e-10);
    let plain = run(
        &times,
        &signatures,
        NormalizedEdit::full(),
        0.0,
        6.0,
        2.0,
        2.0,
    )
    .0;
    assert!(!plain.is_empty());
    for rate in super::super::edit::INTERPOLATION_RATES {
        let edit = NormalizedEdit {
            tidy: true,
            interpolate_fps: Some(rate),
            ..NormalizedEdit::full()
        };
        let boundary = output_boundary_cost(&times, &signatures, 0, 48, 24.0, edit).unwrap();
        assert!(
            score(typical, boundary) >= MIN_SCORE,
            "{rate}: {boundary} / {typical}"
        );
        let (result, reason) = run(&times, &signatures, edit, 0.0, 6.0, 2.0, 2.0);
        assert_eq!(reason, None, "{rate}: {result:?}");
        // Every 2-second window of a 2-second period loops; the interpolated
        // boundary check may rank the ties differently, but must offer as many
        // full-period candidates as the plain search.
        assert_eq!(result.len(), plain.len(), "{rate}: {result:?}");
        for candidate in &result {
            assert!(
                (candidate.end_seconds - candidate.start_seconds - 2.0).abs() < 1e-8
                    && candidate.score >= MIN_SCORE,
                "{rate}: {candidate:?}"
            );
        }
    }
}

#[test]
fn invalid_parameters_and_timestamps_are_rejected() {
    for (min, max) in [
        (0.0, 2.0),
        (3.0, 2.0),
        (f64::NAN, 2.0),
        (2.0, f64::INFINITY),
    ] {
        assert!(validate_lengths(min, max).is_err());
    }
    let times = [0.0, 0.1, 0.1, 0.3];
    assert!(
        search(
            &times,
            &vec![Signature([0; frames::CELLS]); 4],
            24.0,
            NormalizedEdit::full(),
            0.0,
            1.0,
            0.2,
            1.0,
            &|_| {}
        )
        .is_err()
    );
}

#[test]
fn bounded_heap_keeps_distinct_best_pairs() {
    let mut heap = BinaryHeap::new();
    for index in 0..1000 {
        let pair = Pair {
            start: index,
            end: index + 1,
            cost: index as f64,
            span: 1.0,
        };
        retain(&mut heap, pair.clone());
        retain(&mut heap, pair);
    }
    assert_eq!(heap.len(), KEEP_PAIRS);
    assert_eq!(heap.peek().unwrap().cost, 127.0);
}

#[test]
fn microsecond_rounding_must_not_admit_an_excluded_frame() {
    assert!(!safe_microsecond_boundaries(73.0 / 24.0, 121.0 / 24.0));
    assert!(!safe_microsecond_boundaries(74.0 / 24.0, 122.0 / 24.0));
    assert!(safe_microsecond_boundaries(3.0, 5.0));
    assert!(safe_microsecond_boundaries(3.125, 5.125));
}

fn fixture(name: &str, bytes: &[u8]) -> (tempfile::TempDir, std::path::PathBuf) {
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join(name);
    std::fs::write(&input, bytes).unwrap();
    (temp, input)
}

#[test]
fn bundled_loop_analysis_is_read_only_and_respects_window() {
    let bytes = include_bytes!("../../tests/fixtures/media/loop-6s.mp4");
    let (_temp, input) = fixture("loop.mp4", bytes);
    let edit = NormalizedEdit::normalize(
        super::super::edit::EditInput {
            start: Some(0.5),
            end: Some(4.5),
            speed: Some(0.5),
            ..Default::default()
        },
        6.0,
    )
    .unwrap();
    let report = analyze(&input, edit, 1.5, 3.5, &|_| {}).unwrap();
    assert!((report.duration_seconds - 6.0).abs() < 1e-8, "{report:?}");
    assert!((report.nominal_fps - 24.0).abs() < 1e-8, "{report:?}");
    assert_eq!(report.frames, 96, "{report:?}");
    assert_eq!(report.reason, None, "{report:?}");
    assert!(!report.candidates.is_empty(), "{report:?}");
    for candidate in &report.candidates {
        assert!(candidate.start_seconds >= 0.5 && candidate.end_seconds <= 4.5);
        assert!(
            (candidate.end_seconds - candidate.start_seconds - 2.0).abs() <= 1.0 / 24.0,
            "{candidate:?}"
        );
    }
    assert_eq!(std::fs::read(&input).unwrap(), bytes);
}

#[test]
fn absolute_track_offset_only_changes_the_reader_range() {
    let bytes = include_bytes!("../../tests/fixtures/media/loop-6s.mp4");
    let (_temp, input) = fixture("loop.mp4", bytes);
    let mut info = source::probe(&input).unwrap();
    info.track_start_seconds = 7.0;
    info.track_start_time = unsafe { CMTime::new(7, 1) };
    let range = reader_range(&info, 1.0, 3.0);
    assert_eq!(unsafe { range.start.seconds() }, 8.0);
    assert_eq!(unsafe { range.duration.seconds() }, 2.25);
    let final_range = reader_range(&info, 5.0, 6.0);
    assert_eq!(unsafe { final_range.start.seconds() }, 12.0);
    assert_eq!(unsafe { final_range.duration.seconds() }, 1.0);
    let edit = NormalizedEdit::normalize(
        super::super::edit::EditInput {
            start: Some(1.0),
            end: Some(3.0),
            ..Default::default()
        },
        info.duration_seconds,
    )
    .unwrap();
    let report = analyze(&input, edit, 2.0, 2.0, &|_| {}).unwrap();
    assert_eq!(report.reason, None, "{report:?}");
    assert_eq!(report.candidates.len(), 1, "{report:?}");
    assert_eq!(
        (
            report.candidates[0].start_seconds,
            report.candidates[0].end_seconds
        ),
        (1.0, 3.0)
    );
    assert_eq!(std::fs::read(&input).unwrap(), bytes);
}

#[test]
fn bundled_non_loop_fixture_returns_no_match() {
    let bytes = include_bytes!("../../tests/fixtures/media/motion-4s.mp4");
    let (_temp, input) = fixture("motion.mp4", bytes);
    let report = analyze(&input, NormalizedEdit::full(), 1.5, 3.5, &|_| {}).unwrap();
    assert_eq!(report.reason, Some(LoopEmptyReason::NoMatch), "{report:?}");
    assert!(report.candidates.is_empty());
}

fn actual_seam_score(output: &Path) -> f64 {
    let mut samples = frames::sample(output, &mut |_| {}).unwrap();
    let count = samples.times.len();
    let mut steps: Vec<_> = samples
        .times
        .windows(2)
        .zip(samples.signatures.windows(2))
        .map(|(times, signatures)| {
            signatures[0].distance(&signatures[1]) / ((times[1] - times[0]) * COARSE_HZ)
        })
        .filter(|step| *step >= MOTION_FLOOR)
        .collect();
    steps.sort_by(f64::total_cmp);
    let typical = steps[steps.len() / 2];
    samples.times.push(samples.info.duration_seconds);
    samples.signatures.push(samples.signatures[0].clone());
    let cost = output_boundary_cost(
        &samples.times,
        &samples.signatures,
        0,
        count,
        samples.info.nominal_fps,
        NormalizedEdit::full(),
    )
    .unwrap();
    score(typical, cost)
}

#[test]
fn rendered_candidates_keep_safe_seams_for_plain_tidy_and_interpolation() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    let bytes = include_bytes!("../../tests/fixtures/media/loop-6s.mp4");
    let (temp, input) = fixture("loop.mp4", bytes);
    for (name, tidy, interpolate) in [
        ("plain", false, None),
        ("tidy", true, None),
        ("60", true, Some(60)),
        ("120", true, Some(120)),
        ("240", true, Some(240)),
    ] {
        let edit = NormalizedEdit {
            tidy,
            interpolate_fps: interpolate,
            ..NormalizedEdit::full()
        };
        let report = analyze(&input, edit, 1.5, 3.5, &|_| {}).unwrap();
        if let Some(candidate) = report.candidates.first() {
            let selected = NormalizedEdit::normalize(
                super::super::edit::EditInput {
                    start: Some(candidate.start_seconds),
                    end: Some(candidate.end_seconds),
                    tidy_frames: tidy,
                    interpolate_fps: interpolate,
                    ..Default::default()
                },
                6.0,
            )
            .unwrap();
            let output = temp.path().join(format!("{name}.mov"));
            super::super::transcode::transcode_edited(&input, &output, selected, &|_| {}).unwrap();
            super::super::media::verify_mov(&output).unwrap();
            if let Some(rate) = interpolate {
                // Synthesized frames carry model jitter of a few hundredths per
                // step, which the velocity-based score magnifies at high rates.
                // Judge the rendered seam against its own neighbourhood instead:
                // the wrap step must look like any other synthesized-to-real step.
                let samples = frames::sample(&output, &mut |_| {}).unwrap();
                let n = samples.times.len();
                assert_eq!(n as i32, 2 * rate, "{name}: {n} frames");
                let step =
                    |a: usize, b: usize| samples.signatures[a].distance(&samples.signatures[b]);
                let mut local: Vec<f64> = (n - 11..n - 1).map(|i| step(i, i + 1)).collect();
                local.sort_by(f64::total_cmp);
                let median = local[local.len() / 2];
                let wrap = step(n - 1, 0);
                assert!(
                    wrap <= 2.0 * median,
                    "{name}: wrap step {wrap} vs local median {median}, candidate={candidate:?}"
                );
            } else {
                let actual = actual_seam_score(&output);
                assert!(
                    actual >= 0.70,
                    "{name}: prediction={}, actual={actual}, candidate={candidate:?}",
                    candidate.score
                );
            }
        } else {
            panic!("a loop should be found in every output mode: {name}: {report:?}");
        }
    }
    assert_eq!(std::fs::read(&input).unwrap(), bytes);
}

#[test]
fn whole_selection_seam_is_scored_alongside_candidates() {
    // loop-6s holds exactly three 2-second periods, so the full clip wraps
    // cleanly while a 2.5-period window does not; motion-4s never loops.
    let bytes = include_bytes!("../../tests/fixtures/media/loop-6s.mp4");
    let (_temp, input) = fixture("loop.mp4", bytes);
    let full = analyze(&input, NormalizedEdit::full(), 2.0, 30.0, &|_| {}).unwrap();
    let seam = full.selection_seam.expect("full clip has enough frames");
    // The synthetic dot quantizes to roughly 0.8 on this scale even for a
    // perfect seam, so compare against the best internal candidate.
    let best = full.candidates.iter().map(|c| c.score).fold(0.0, f64::max);
    assert!(seam >= MIN_SCORE && seam >= best - 0.05, "{full:?}");
    let edit = NormalizedEdit::normalize(
        super::super::edit::EditInput {
            end: Some(5.0),
            ..Default::default()
        },
        6.0,
    )
    .unwrap();
    let partial = analyze(&input, edit, 2.0, 30.0, &|_| {}).unwrap();
    let broken = partial.selection_seam.expect("partial window still scores");
    assert!(broken < MIN_SCORE, "{partial:?}");
    assert!(
        !partial.candidates.is_empty(),
        "internal loops are still offered"
    );
    let motion = include_bytes!("../../tests/fixtures/media/motion-4s.mp4");
    let (_temp2, motion_input) = fixture("motion.mp4", motion);
    let plain = analyze(&motion_input, NormalizedEdit::full(), 2.0, 30.0, &|_| {}).unwrap();
    assert!(
        plain.selection_seam.is_some_and(|score| score < MIN_SCORE),
        "{plain:?}"
    );
    assert_eq!(plain.reason, Some(LoopEmptyReason::NoMatch));
    // Static or tiny selections have no seam to rate.
    let times = regular(3, 24.0);
    let still = vec![Signature([90; frames::CELLS]); 3];
    assert_eq!(
        selection_seam(&times, &still, 24.0, NormalizedEdit::full(), 0.0, 0.125),
        None
    );
}
