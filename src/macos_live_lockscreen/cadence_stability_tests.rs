//! Stability regressions for repeat-heavy sources and bounded interpolation.

use super::super::{frames, interpolate, source, transcode};
use frames::{CELLS, Signature};
use std::fs;

fn repeated_ramp(distinct: usize, copies: usize) -> Vec<Signature> {
    (0..distinct)
        .flat_map(|index| std::iter::repeat_n(Signature([(index * 10) as u8; CELLS]), copies))
        .collect()
}

#[test]
fn repeated_majorities_keep_each_real_motion_step() {
    for copies in [2, 5, 20] {
        let signatures = repeated_ramp(24, copies);
        let (repeated, typical) = frames::repeated_frames(&signatures);
        assert_eq!(typical, 10.0, "{copies} copies");
        assert_eq!(
            repeated.iter().filter(|&&value| value).count(),
            24 * (copies - 1)
        );
        for (index, &is_repeat) in repeated.iter().enumerate() {
            assert_eq!(
                is_repeat,
                index % copies != 0,
                "{copies} copies, frame {index}"
            );
        }
    }
}

#[test]
fn static_sparse_cuts_and_slow_motion_remain_conservative() {
    for signatures in [
        vec![Signature([20; CELLS]); 120],
        repeated_ramp(2, 60),
        repeated_ramp(3, 40),
        (0..120)
            .map(|frame| {
                let mut values = [0; CELLS];
                values[..frame].fill(1);
                Signature(values)
            })
            .collect(),
    ] {
        let (repeated, _) = frames::repeated_frames(&signatures);
        assert!(repeated.iter().all(|&value| !value));
    }
    // The existing median path, including its low-repeat behavior, is kept.
    let mut signatures = repeated_ramp(24, 1);
    signatures.insert(7, signatures[6].clone());
    let (repeated, typical) = frames::repeated_frames(&signatures);
    assert_eq!(typical, 10.0);
    assert_eq!(repeated.iter().filter(|&&value| value).count(), 1);
    assert!(repeated[7]);
}

#[test]
fn majority_repeat_timing_covers_every_slot_and_holds_unsafe_tail() {
    for copies in [2, 5, 20] {
        let signatures = repeated_ramp(24, copies);
        let times: Vec<f64> = (0..signatures.len()).map(|i| i as f64 / 120.0).collect();
        for speed in [0.25, 0.5, 1.0, 2.0] {
            let tidy = frames::tidy_plan(
                &times,
                &signatures,
                120.0,
                speed,
                0.0..times.len() as f64 / 120.0,
                &frames::synthetic_repeat_evidence(&signatures),
            );
            assert_eq!((tidy.kept, tidy.dropped), (24, 24 * (copies - 1)));
            assert!((tidy.output_fps - 120.0 / copies as f64 * speed).abs() < 1e-9);
            for rate in [120, 240] {
                let plan = frames::smooth_plan(&tidy, rate);
                let expected =
                    (signatures.len() as f64 / 120.0 / speed * f64::from(rate)).round() as usize;
                assert_eq!(plan.frames, expected);
                let slots: Vec<(i64, f32)> = times
                    .iter()
                    .filter_map(|time| plan.segment((time * 1_000_000.0).round() as i64))
                    .flat_map(|segment| segment.slots.clone())
                    .collect();
                assert_eq!(slots.len(), expected);
                assert_eq!(
                    slots.iter().map(|slot| slot.0).collect::<Vec<_>>(),
                    (0..expected as i64).collect::<Vec<_>>()
                );
                assert!(slots.iter().all(|(_, phase)| *phase >= 0.0 && *phase < 1.0));
                // This ramp's wrap is a 230-level cut. Its interval and two
                // neighbors on either side hold; all other off-grid slots
                // remain synthesized at their original times.
                let expected_synthesized = (0..expected)
                    .filter(|slot| {
                        let source_index = slot * 24 / expected;
                        (2..21).contains(&source_index) && !(slot * 24).is_multiple_of(expected)
                    })
                    .count();
                assert_eq!(plan.synthesized_frames(), expected_synthesized);
                // Even the 95%-repeat, quarter-speed tail covers every slot.
                let tail_time = times[times.len() - copies];
                let tail = plan
                    .segment((tail_time * 1_000_000.0).round() as i64)
                    .unwrap();
                assert_eq!(tail.slots.last().unwrap().0, expected as i64 - 1);
                assert!(tail.slots.iter().all(|(_, phase)| *phase == 0.0));
            }
        }
    }
}

#[test]
fn bounded_interpolation_matches_one_submission_and_restarts_safely() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("motion.mp4");
    fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    let source::VideoInput {
        reader,
        track_output,
        info,
    } = source::open_input_as(&input, objc2_core_video::kCVPixelFormatType_64RGBAHalf).unwrap();
    assert!(unsafe { reader.startReading() });
    let decoded: Vec<_> = (0..13)
        .map(|_| {
            let sample = unsafe { track_output.copyNextSampleBuffer() }.unwrap();
            unsafe { sample.image_buffer() }.unwrap()
        })
        .collect();
    let phases: Vec<f32> = (1..40).map(|i| i as f32 / 40.0).collect();
    let baseline = interpolate::Interpolator::new(info.width, info.height, &info.quality).unwrap();
    let batched = interpolate::Interpolator::new(info.width, info.height, &info.quality).unwrap();
    let control = interpolate::Interpolator::new(info.width, info.height, &info.quality).unwrap();
    // First pair is random, second sequential, third jumps back to an already
    // used pair, and the last represents the wrap-around tail.
    for (first, last) in [(0, 6), (6, 12), (0, 6), (12, 0)] {
        let reference = baseline
            .between_reference_for_test(&decoded[first], &decoded[last], &phases)
            .unwrap();
        let expected: Vec<_> = reference
            .iter()
            .map(|buffer| Signature::from_pixel_buffer(buffer).unwrap())
            .collect();
        drop(reference);
        // Verify that the reference itself is stable before judging batching.
        // Keep the same strict threshold for both comparisons.
        let repeated = control
            .between_reference_for_test(&decoded[first], &decoded[last], &phases)
            .unwrap();
        for (actual, expected) in repeated.iter().zip(&expected) {
            assert!(
                Signature::from_pixel_buffer(actual)
                    .unwrap()
                    .distance(expected)
                    < 0.25,
                "identical full submissions diverged; frame-processor reference is unstable"
            );
        }
        drop(repeated);
        let mut actual = Vec::new();
        for chunk in phases.chunks(batched.batch_limit()) {
            let buffers = batched
                .between(&decoded[first], &decoded[last], chunk)
                .unwrap();
            assert!(buffers.len() <= interpolate::MAX_BATCH_FRAMES);
            actual.extend(
                buffers
                    .iter()
                    .map(|buffer| Signature::from_pixel_buffer(buffer).unwrap()),
            );
        }
        for (index, (actual, expected)) in actual.iter().zip(&expected).enumerate() {
            // VideoToolbox's GPU motion estimation is not bit-exact across
            // sessions. Allow less than a quarter of one 8-bit luma level;
            // phase changes or reordered destinations differ far more.
            assert!(
                actual.distance(expected) < 0.25,
                "pair {first}->{last}, phase {} changed: {}",
                phases[index],
                actual.distance(expected)
            );
        }
        assert_eq!(actual.len(), phases.len());
    }
    assert!(
        batched
            .between(&decoded[0], &decoded[6], &phases)
            .unwrap_err()
            .to_string()
            .contains("batch exceeds")
    );
}

#[test]
fn quarter_speed_interpolation_writes_exact_grid_with_bounded_batches() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    use super::super::edit::{EditInput, NormalizedEdit};
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("motion.mp4");
    fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    let output = temp.path().join("quarter-speed.mov");
    let edit = NormalizedEdit::normalize(
        EditInput {
            start: Some(0.0),
            end: Some(0.5),
            speed: Some(0.25),
            interpolate_fps: Some(240),
            ..Default::default()
        },
        4.0,
    )
    .unwrap();
    let report = transcode::transcode_edited(&input, &output, edit, &|_| {}).unwrap();
    assert_eq!(report.frames, 480);
    let tidy = report.tidy.unwrap();
    assert_eq!(tidy.dropped_frames, 0);
    let originals = frames::sample_range(
        &input,
        Some(unsafe {
            objc2_core_media::CMTimeRange::new(
                objc2_core_media::CMTime::new(0, 24),
                objc2_core_media::CMTime::new(1, 2),
            )
        }),
        &mut |_| {},
    )
    .unwrap();
    let source_plan = frames::tidy_plan(
        &originals.times,
        &originals.signatures,
        24.0,
        0.25,
        0.0..0.5,
        &originals.exact_repeats,
    );
    assert_eq!(
        tidy.synthesized_frames,
        Some(frames::smooth_plan(&source_plan, 240).synthesized_frames())
    );
    assert!((tidy.output_seconds - 2.0).abs() < 1e-9);
    super::super::media::verify_mov(&output).unwrap();
    let samples = frames::sample(&output, &mut |_| {}).unwrap();
    assert_eq!(samples.times.len(), 480);
    for (index, time) in samples.times.iter().enumerate() {
        assert!(
            (time - index as f64 / 240.0).abs() < 1e-6,
            "frame {index}: {time}"
        );
    }
    assert_eq!(
        fs::read(&input).unwrap(),
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4")
    );
}
