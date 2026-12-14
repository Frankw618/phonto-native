//! Container validation and source/encoded-media integration regressions.

use super::*;

#[test]
fn static_media_checks_reject_truncated_or_incompatible_assets() {
    let f = Fixture::new();
    let mov = f._root.path().join("test.mov");
    fs::write(&mov, mov_fixture()).unwrap();
    media::verify_mov(&mov).unwrap();
    let mut bad = mov_fixture();
    let profile = bad.windows(4).position(|v| v == b"hvcC").unwrap() + 5;
    bad[profile] = 1;
    fs::write(&mov, bad).unwrap();
    let error = media::verify_mov(&mov).unwrap_err();
    assert!(
        super::protocol::detail(&error).is_some_and(|d| d.contains("Main10")),
        "{error:#}"
    );
    fs::write(&mov, b"truncated").unwrap();
    assert!(media::verify_mov(&mov).is_err());
    let png = f._root.path().join("test.png");
    fs::write(&png, png_fixture()).unwrap();
    media::verify_png(&png).unwrap();
    fs::write(&png, b"not png").unwrap();
    let error = media::verify_png(&png).unwrap_err();
    assert!(
        super::protocol::detail(&error).is_some_and(|d| d.contains("thumbnail")),
        "{error:#}"
    );
}

#[test]
fn unreadable_source_and_too_short_clip_explain_themselves() {
    use super::edit::{EditInput, NormalizedEdit};
    let f = Fixture::new();
    // The fixture "source" is not a video file at all.
    let error = super::source::probe(&f.source).unwrap_err();
    assert_eq!(super::protocol::code(&error), "invalid_input");
    assert!(
        super::protocol::detail(&error).is_some_and(|d| d.contains("video")),
        "{error:#}"
    );
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("motion.mp4");
    fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    let info = super::source::probe(&input).unwrap();
    let edit = NormalizedEdit::normalize(
        EditInput {
            start: Some(1.0),
            end: Some(1.02),
            speed: None,
            ..Default::default()
        },
        info.duration_seconds,
    )
    .unwrap();
    let error =
        super::transcode::transcode_edited(&input, &temp.path().join("short.mov"), edit, &|_| {})
            .unwrap_err();
    assert_eq!(
        super::protocol::code(&error),
        "encoding_failed",
        "{error:#}"
    );
    assert!(
        super::protocol::detail(&error).is_some_and(|d| d.contains("two frames")),
        "{error:#}"
    );
}

#[test]
#[ignore = "requires an explicitly provided local test video; writes only to TempDir"]
fn video_toolbox_transcode_matches_verifier() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    let source =
        std::env::var_os("PHONTO_TEST_VIDEO").expect("set PHONTO_TEST_VIDEO to a local test clip");
    let _ = env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("debug"))
        .is_test(true)
        .try_init();
    let temp = tempfile::Builder::new()
        .prefix("phonto-transcode-")
        .tempdir()
        .unwrap();
    let output = temp.path().join("output.mov");
    let read_option = |key: &str| {
        std::env::var(key)
            .ok()
            .map(|s| s.parse::<f64>().expect("test edit option must be a number"))
    };
    let info = super::source::probe(Path::new(&source)).unwrap();
    let edit = super::edit::NormalizedEdit::normalize(
        super::edit::EditInput {
            output: super::edit::OutputOptions {
                super_resolution: clap::ValueEnum::from_str(
                    &std::env::var("PHONTO_TEST_SUPER_RESOLUTION").unwrap_or_else(|_| "off".into()),
                    false,
                )
                .unwrap(),
                quality: clap::ValueEnum::from_str(
                    &std::env::var("PHONTO_TEST_QUALITY").unwrap_or_else(|_| "standard".into()),
                    false,
                )
                .unwrap(),
            },
            start: read_option("PHONTO_TEST_START"),
            end: read_option("PHONTO_TEST_END"),
            speed: read_option("PHONTO_TEST_SPEED"),
            tidy_frames: std::env::var_os("PHONTO_TEST_TIDY").as_deref()
                == Some(std::ffi::OsStr::new("1")),
            interpolate_fps: std::env::var("PHONTO_TEST_INTERPOLATE_FPS")
                .ok()
                .map(|s| s.parse().expect("integer interpolation rate")),
        },
        info.duration_seconds,
    )
    .unwrap();
    let encode = || {
        super::transcode::transcode_edited(Path::new(&source), &output, edit, &|_| {})
            .and_then(|report| media::verify_output(&output, Some(&report)).map(|_| ()))
    };
    let encode_format = || match std::env::var("PHONTO_TEST_PIXEL_FORMAT").ok().as_deref() {
        Some("rgba-half") => super::transcode::with_test_decode_format(
            objc2_core_video::kCVPixelFormatType_64RGBAHalf,
            encode,
        ),
        Some("nv12") => super::transcode::with_test_decode_format(
            objc2_core_video::kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            encode,
        ),
        Some("p010") => super::transcode::with_test_decode_format(
            objc2_core_video::kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            encode,
        ),
        Some(_) => panic!("test pixel format must be rgba-half, nv12 or p010"),
        None => encode(),
    };
    let encode_quality = || match std::env::var("PHONTO_TEST_CONSTANT_QUALITY").ok() {
        Some(quality) => super::transcode::with_test_constant_quality(
            quality.parse().expect("quality in 0...1"),
            encode_format,
        ),
        None => encode_format(),
    };
    let encode_lookahead = || match std::env::var("PHONTO_TEST_LOOKAHEAD").ok() {
        Some(frames) => super::transcode::with_test_lookahead(
            frames.parse().expect("lookahead in 0...32"),
            encode_quality,
        ),
        None => encode_quality(),
    };
    let result = match std::env::var("PHONTO_TEST_BITRATE_BPS").ok() {
        Some(rate) => super::transcode::with_test_bitrate(
            rate.parse().expect("positive integer bitrate"),
            encode_lookahead,
        ),
        None => encode_lookahead(),
    };
    if let Err(error) = result {
        let retained = temp.keep();
        panic!(
            "real-media validation failed: {error:#}; diagnostic output retained at {}",
            retained.display()
        );
    }
    if std::env::var_os("PHONTO_KEEP_TEST_OUTPUT").as_deref() == Some(std::ffi::OsStr::new("1")) {
        println!("Validated output retained at {}", temp.keep().display());
    }
}

#[test]
fn unknown_hvcc_layer_count_requires_a_multilayer_vps() {
    let f = Fixture::new();
    let output = f._root.path().join("layers.mov");
    for (header_layers, vps_layers, allowed) in [
        (0, 2, true),
        (2, 2, true),
        (0, 1, false),
        (2, 1, false),
        (1, 2, true),
    ] {
        let mut bytes = mov_fixture();
        let hvcc = bytes.windows(4).position(|v| v == b"hvcC").unwrap() + 4;
        bytes[hvcc + 21] = (header_layers << 3) | 3;
        // Fixture contains one VPS; its fourth NAL byte holds max_sub_layers_minus1.
        bytes[hvcc + 31] = (vps_layers - 1) << 1;
        fs::write(&output, bytes).unwrap();
        let result = media::verify_mov(&output);
        assert_eq!(
            result.is_ok(),
            allowed,
            "hvcC={header_layers}, VPS={vps_layers}"
        );
        if let Err(error) = result {
            assert!(
                super::protocol::detail(&error).is_some_and(|d| d.contains("temporal layer")),
                "{error:#}"
            );
        }
    }
}

#[test]
fn multilayer_vps_cannot_hide_a_single_layer_payload() {
    let f = Fixture::new();
    let output = f._root.path().join("single-layer.mov");
    let mut bytes = mov_fixture();
    let data = bytes.windows(4).position(|v| v == b"mdat").unwrap() + 4;
    bytes[data + 12] = 1; // Both VCL NALs now use temporal_id 0.
    fs::write(&output, bytes).unwrap();
    assert!(media::verify_mov(&output).is_err());
}

#[test]
fn sample_description_terminator_does_not_allow_trailing_movie_garbage() {
    let f = Fixture::new();
    let output = f._root.path().join("trailing.mov");
    let mut bytes = mov_fixture();
    bytes.extend([0; 4]);
    fs::write(&output, bytes).unwrap();
    assert!(media::verify_mov(&output).is_err());
}

#[test]
fn probe_reports_the_sample_span_when_the_container_overstates_its_duration() {
    let temp = tempfile::tempdir().unwrap();
    let fragmented = temp.path().join("fragmented.mp4");
    fs::write(
        &fragmented,
        include_bytes!("../../tests/fixtures/media/fragmented-duration.mp4"),
    )
    .unwrap();
    // AVFoundation reports about 8.08 s for this fragmented file while its 96
    // samples end near 4.08 s; the source metadata must follow the samples.
    let info = super::source::probe(&fragmented).unwrap();
    assert!(
        info.duration_seconds > 3.9 && info.duration_seconds < 4.2,
        "{info:?}"
    );
    // The header-derived nominal rate (96 frames over a doubled duration) is
    // wrong too; the cadence of the samples themselves is 24 fps.
    assert!((info.nominal_fps - 24.0).abs() < 0.5, "{info:?}");
    let plain = temp.path().join("motion.mp4");
    fs::write(
        &plain,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    let info = super::source::probe(&plain).unwrap();
    assert!((info.duration_seconds - 4.0).abs() < 0.001, "{info:?}");
}

#[test]
fn single_layer_movie_explains_the_missing_enhancement_layer() {
    let f = Fixture::new();
    let output = f._root.path().join("single-layer.mov");
    let mut bytes = mov_fixture();
    let data = bytes.windows(4).position(|v| v == b"mdat").unwrap() + 4;
    bytes[data + 12] = 1; // Both VCL NALs now use temporal_id 0.
    fs::write(&output, bytes).unwrap();
    let error = media::verify_mov(&output).unwrap_err();
    assert_eq!(super::protocol::code(&error), "validation_failed");
    let detail = super::protocol::detail(&error).expect("temporal-layer failure carries a detail");
    assert!(detail.contains("base temporal layer"), "{detail}");
    assert!(
        format!("{error:#}")
            .contains("does not contain both a base and enhancement temporal layer"),
        "{error:#}"
    );
    // The technical message keeps the measured layer counts for diagnosis.
    assert!(format!("{error:#}").contains("VCL counts"), "{error:#}");
}

#[test]
fn check_command_stages_in_a_scratch_directory_and_removes_it() {
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("motion.mp4");
    let original = include_bytes!("../../tests/fixtures/media/motion-4s.mp4");
    fs::write(&input, original).unwrap();
    let scratch = temp.path().join("scratch");
    fs::create_dir_all(&scratch).unwrap();
    let (reporter, bytes) = json_reporter();
    let result = super::api::check_at(
        &input,
        super::edit::EditInput::default(),
        &scratch,
        &reporter,
    );
    let lines = json_lines(&bytes);
    match result {
        Ok(()) => {
            let last = lines.last().unwrap();
            super::protocol::validate_wire_value(last).unwrap();
            assert_eq!(last["command"], "check");
            assert_eq!(last["status"], "compatible");
            assert_eq!(last["frames"], 96);
        }
        Err(error) => {
            // The synthetic clip may legitimately fail the temporal-layer guard
            // on this encoder; the check then explains why, like an import would.
            assert_eq!(
                super::protocol::code(&error),
                "validation_failed",
                "{error:#}"
            );
            assert!(super::protocol::detail(&error).is_some(), "{error:#}");
            assert!(lines.iter().all(|line| line["type"] != "result"));
        }
    }
    assert!(
        fs::read_dir(&scratch).unwrap().next().is_none(),
        "the check must remove everything it staged"
    );
    assert_eq!(fs::read(&input).unwrap(), original);
}

#[test]
fn bundled_fixture_transcode_preserves_frames_timing_and_enforces_layer_guard() {
    use super::{
        edit::{EditInput, NormalizedEdit},
        source, transcode,
    };
    use objc2_av_foundation::AVAssetReaderStatus;
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("synthetic-source.mp4");
    let original = include_bytes!("../../tests/fixtures/media/motion-4s.mp4");
    fs::write(&input, original).unwrap();
    let info = source::probe(&input).unwrap();
    assert!((info.duration_seconds - 4.0).abs() < 0.0001);
    assert_eq!((info.width, info.height), (640, 360));
    for speed in [0.5, 1.0, 2.0] {
        let output = temp.path().join(format!("edited-{speed}.mov"));
        let edit = NormalizedEdit::normalize(
            EditInput {
                start: Some(1.0),
                end: Some(3.0),
                speed: Some(speed),
                ..Default::default()
            },
            info.duration_seconds,
        )
        .unwrap();
        let progress = std::cell::RefCell::new(Vec::new());
        let report = transcode::transcode_edited(&input, &output, edit, &|fraction| {
            progress.borrow_mut().push(fraction);
        })
        .unwrap();
        let progress = progress.into_inner();
        assert_eq!(progress.last(), Some(&1.0));
        assert!(progress.windows(2).all(|pair| pair[0] <= pair[1]));
        assert!(
            progress[..progress.len() - 1]
                .iter()
                .all(|value| *value < 1.0)
        );
        assert_eq!(report.frames, 48);
        assert!(report.tidy.is_none());
        // Some Apple encoder/OS combinations emit only base-layer frames for
        // retimed synthetic inputs despite a two-layer VPS. Keep the established
        // 1x compatibility gate and reject unsupported retimed outputs explicitly.
        let verification = media::verify_mov(&output);
        if speed == 1.0 {
            verification.unwrap();
            let layers = media::layer_report(&output).unwrap().unwrap();
            assert!(
                layers.vcl_counts[0] > 0 && layers.vcl_counts[1..].iter().any(|&n| n > 0),
                "{layers:?}"
            );
        } else if let Err(error) = verification {
            assert!(
                format!("{error:#}")
                    .contains("does not contain both a base and enhancement temporal layer"),
                "unexpected container failure: {error:#}"
            );
            eprintln!(
                "synthetic {speed}x output was correctly rejected by the temporal-layer guard: {error:#}"
            );
        }
        let decoded = source::open_input(&output).unwrap();
        // AVAssetWriter's current MOV time base can quantize the final
        // duration by one tick (e.g. 48fps in a 600-tick track). Do not
        // confuse its derived nominal rate with lost/repeated frames.
        let tick = 1.0 / f64::from(decoded.info.duration_time.timescale);
        assert!(
            (decoded.info.duration_seconds - 2.0 / speed).abs() <= tick + 0.000001,
            "speed={speed}, metadata={:?}",
            decoded.info
        );
        assert!((decoded.info.nominal_fps - 48.0 / decoded.info.duration_seconds).abs() < 0.001);
        assert!(unsafe { decoded.reader.startReading() });
        let mut count = 0;
        let mut previous: Option<f64> = None;
        while let Some(sample) = unsafe { decoded.track_output.copyNextSampleBuffer() } {
            let pts = unsafe { sample.presentation_time_stamp().seconds() };
            if let Some(previous) = previous {
                assert!((pts - previous - 1.0 / (24.0 * speed)).abs() <= tick + 0.000001);
            } else {
                assert!(pts.abs() < 0.0001);
            }
            previous = Some(pts);
            count += 1;
        }
        assert_eq!(
            unsafe { decoded.reader.status() },
            AVAssetReaderStatus::Completed
        );
        assert_eq!(
            count, 48,
            "speed changes cadence without dropping/repeating clip frames"
        );
    }
    assert_eq!(fs::read(input).unwrap(), original);
}

#[test]
fn bundled_fixture_import_never_publishes_unverified_temporal_media() {
    use super::{api, edit::EditInput, protocol, source};
    let fixture = Fixture::new();
    let original = include_bytes!("../../tests/fixtures/media/motion-4s.mp4");
    fs::write(&fixture.source, original).unwrap();
    let before = fs::read(&fixture.paths.manifest).unwrap();
    let result = api::import_at(
        &fixture.paths,
        api::ImportOptions {
            video: fixture.source.clone(),
            name: None,
            remove: false,
            dry_run: false,
            verify: false,
            edit: EditInput::default(),
            if_exists: api::IfExists::Skip,
            source_token: None,
            expected_variant: None,
            json: false,
        },
        source::probe,
        false,
    );
    let id = install::asset_id(&fixture.source);
    match result {
        Ok(()) => install::verify_installed(&fixture.paths, &id).unwrap(),
        Err(error) => {
            assert_eq!(protocol::code(&error), "validation_failed", "{error:#}");
            assert!(
                format!("{error:#}")
                    .contains("does not contain both a base and enhancement temporal layer")
            );
            assert_eq!(fs::read(&fixture.paths.manifest).unwrap(), before);
            assert!(
                fixture
                    .paths
                    .resources(&id)
                    .iter()
                    .all(|path| !path.exists())
            );
        }
    }
    assert_eq!(fs::read(&fixture.source).unwrap(), original);
}

#[test]
fn tidy_preserves_a_variable_frame_rate_final_hold() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    let temp = tempfile::tempdir().unwrap();
    let source = temp.path().join("vfr-tail.mp4");
    fs::write(
        &source,
        include_bytes!("../../tests/fixtures/media/vfr-tail-6s.mp4"),
    )
    .unwrap();
    let info = super::source::probe(&source).unwrap();
    assert!((info.duration_seconds - 6.0).abs() < 0.01);
    for (index, (start, end, speed, rate)) in [
        (0.0, 6.0, 1.0, None),
        (0.0, 6.0, 2.0, None),
        (1.25, 4.75, 1.0, None),
        (1.25, 4.75, 2.0, None),
        (0.0, 6.0, 2.0, Some(120)),
        (1.25, 4.75, 1.0, Some(120)),
    ]
    .into_iter()
    .enumerate()
    {
        let edit = super::edit::NormalizedEdit::normalize(
            super::edit::EditInput {
                output: Default::default(),
                start: Some(start),
                end: Some(end),
                speed: Some(speed),
                tidy_frames: true,
                interpolate_fps: rate,
            },
            info.duration_seconds,
        )
        .unwrap();
        let output = temp.path().join(format!("tidied-{index}.mov"));
        super::transcode::transcode_edited(&source, &output, edit, &|_| {}).unwrap();
        let expected = (end - start) / speed;
        let actual = super::source::probe(&output).unwrap().duration_seconds;
        assert!(
            (actual - expected).abs() <= 1.0 / 120.0,
            "VFR duration: expected {expected}, got {actual}"
        );
        if rate.is_none() {
            let samples = super::frames::sample(&output, &mut |_| {}).unwrap();
            // Preserving the total duration alone is insufficient: the original
            // movement must not be stretched to fill its intentional final hold.
            let last_expected = (95.0 / 24.0 - start) / speed;
            assert!((samples.times.last().unwrap() - last_expected).abs() < 0.001);
            assert!((samples.times[1] - 1.0 / 24.0 / speed).abs() < 0.001);
        }
        media::verify_mov(&output).unwrap();
    }
}

#[test]
fn source_replacement_between_analysis_and_encoding_is_rejected() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    let temp = tempfile::tempdir().unwrap();
    let source = temp.path().join("source.mp4");
    fs::write(
        &source,
        include_bytes!("../../tests/fixtures/media/vfr-tail-6s.mp4"),
    )
    .unwrap();
    let edit = super::edit::NormalizedEdit::normalize(
        super::edit::EditInput {
            tidy_frames: true,
            ..Default::default()
        },
        6.0,
    )
    .unwrap();
    let replaced = std::cell::Cell::new(false);
    let result = super::transcode::transcode_edited(
        &source,
        &temp.path().join("output.mov"),
        edit,
        &|fraction| {
            if fraction > 0.01 && !replaced.replace(true) {
                let previous = temp.path().join("previous.mp4");
                fs::rename(&source, &previous).unwrap();
                fs::copy(&previous, &source).unwrap();
            }
        },
    );
    assert!(replaced.get());
    let Err(error) = result else {
        panic!("An analysis plan must not authorize another source-file identity")
    };
    assert_eq!(super::protocol::code(&error), "invalid_input");
}

#[test]
fn ordinary_transcode_retains_declared_source_color_metadata() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    let temp = tempfile::tempdir().unwrap();
    for (name, bytes) in [
        (
            "sdr",
            include_bytes!("../../tests/fixtures/media/source-quality-8bit-709.mp4").as_slice(),
        ),
        (
            "pq",
            include_bytes!("../../tests/fixtures/media/source-quality-10bit-pq.mp4").as_slice(),
        ),
    ] {
        let input = temp.path().join(format!("{name}.mp4"));
        let output = temp.path().join(format!("{name}.mov"));
        fs::write(&input, bytes).unwrap();
        let source = super::source::probe(&input).unwrap();
        assert!(source.quality.color_primaries.is_some());
        assert!(source.quality.transfer_function.is_some());
        assert!(source.quality.ycbcr_matrix.is_some());
        if name == "pq" {
            assert!(
                source.quality.mastering_display.is_some(),
                "PQ fixture must exercise static mastering metadata"
            );
            assert!(
                source.quality.content_light_level.is_some(),
                "PQ fixture must exercise content-light metadata"
            );
        }
        let edit =
            super::edit::NormalizedEdit::normalize(Default::default(), source.duration_seconds)
                .unwrap();
        super::transcode::transcode_edited(&input, &output, edit, &|_| {}).unwrap();
        let encoded = super::source::probe(&output).unwrap();
        assert_eq!(encoded.quality.bit_depth, Some(10));
        assert_eq!(
            encoded.quality.color_primaries, source.quality.color_primaries,
            "{name} primaries"
        );
        assert_eq!(
            encoded.quality.transfer_function, source.quality.transfer_function,
            "{name} transfer"
        );
        assert_eq!(
            encoded.quality.ycbcr_matrix, source.quality.ycbcr_matrix,
            "{name} matrix"
        );
        assert_eq!(
            encoded.quality.mastering_display, source.quality.mastering_display,
            "{name} mastering display"
        );
        assert_eq!(
            encoded.quality.content_light_level, source.quality.content_light_level,
            "{name} content light"
        );
    }
}

#[test]
fn ordinary_vfr_tail_and_non_frame_aligned_selection_keep_exact_end() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("ordinary-vfr-tail.mp4");
    let original = include_bytes!("../../tests/fixtures/media/vfr-tail-6s.mp4");
    fs::write(&input, original).unwrap();
    let info = super::source::probe(&input).unwrap();
    assert!((info.duration_seconds - 6.0).abs() < 1e-6);
    for (index, (start, end, speed)) in [
        (0.0, 6.0, 1.0),
        (1.03, 5.03, 1.0),
        (1.03, 5.03, 2.0),
        (1.03, 2.02, 1.0),
    ]
    .into_iter()
    .enumerate()
    {
        let edit = super::edit::NormalizedEdit::normalize(
            super::edit::EditInput {
                start: Some(start),
                end: Some(end),
                speed: Some(speed),
                ..Default::default()
            },
            info.duration_seconds,
        )
        .unwrap();
        let output = temp.path().join(format!("ordinary-{index}.mov"));
        let report = super::transcode::transcode_edited(&input, &output, edit, &|_| {}).unwrap();
        assert!(
            report.tidy.is_none(),
            "this regression must exercise ordinary source timing"
        );
        let expected_times: Vec<f64> = (0..96)
            .filter_map(|frame| {
                let pts = f64::from(frame) / 24.0;
                let next = if frame == 95 {
                    6.0
                } else {
                    f64::from(frame + 1) / 24.0
                };
                (pts < end && next > start).then_some((pts.max(start) - start) / speed)
            })
            .collect();
        assert_eq!(
            report.frames,
            expected_times.len(),
            "no lookahead frame may be encoded"
        );
        let actual = super::frames::sample(&output, &mut |_| {}).unwrap();
        let expected_end = (end - start) / speed;
        assert!(
            (actual.info.duration_seconds - expected_end).abs() < 1e-6,
            "ordinary VFR end: expected {expected_end}, got {}",
            actual.info.duration_seconds
        );
        assert_eq!(actual.times.len(), expected_times.len());
        for (actual, expected) in actual.times.iter().zip(expected_times) {
            assert!(
                (actual - expected).abs() < 1e-6,
                "source PTS moved: {actual} vs {expected}"
            );
        }
        media::verify_mov(&output).unwrap();
    }
    assert_eq!(fs::read(input).unwrap(), original);
}

#[test]
fn vfr_check_reports_actual_verified_frame_rate_and_duration() {
    let scratch = tempfile::tempdir().unwrap();
    let input = scratch.path().join("held-tail.mp4");
    fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/vfr-tail-6s.mp4"),
    )
    .unwrap();
    let (reporter, bytes) = json_reporter();
    api::check_at(&input, Default::default(), scratch.path(), &reporter).unwrap();
    let lines = json_lines(&bytes);
    let result = lines.last().unwrap();
    protocol::validate_wire_value(result).unwrap();
    assert_eq!(result["frames"], 96);
    assert_eq!(result["output_duration_seconds"], 6.0);
    assert_eq!(result["output_fps"], 16.0);
    assert_eq!(fs::read_dir(scratch.path()).unwrap().count(), 1);
}

#[test]
fn preview_is_pinned_length_bounded_and_never_overwrites_a_directory() {
    use super::{api, source};
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("motion.mp4");
    let original = include_bytes!("../../tests/fixtures/media/motion-4s.mp4");
    fs::write(&input, original).unwrap();
    let scratch = temp.path().join("scratch");
    fs::create_dir_all(&scratch).unwrap();
    let id = uuid::Uuid::parse_str("16f58bdc-1253-4a02-8a32-37083013592e").unwrap();
    let token = source::inspect(&input).unwrap().confirmation_token();
    let (reporter, bytes) = json_reporter();
    let request = |edit, t| api::check_media(&input, edit, &scratch, &reporter, Some((id, t)));
    request(Default::default(), String::new()).unwrap_err();
    let slow = super::edit::EditInput {
        speed: Some(0.5),
        ..Default::default()
    };
    request(slow, token.clone()).unwrap_err();
    assert_eq!(fs::read_dir(&scratch).unwrap().count(), 0);
    request(Default::default(), token.clone()).unwrap();
    let lines = json_lines(&bytes);
    assert_eq!(lines.last().unwrap()["preview_id"], id.to_string());
    let file = scratch
        .join(format!("phonto-sample-{id}"))
        .join("new-video.mov");
    let content = fs::read(&file).unwrap();
    assert!(!content.is_empty());
    assert_eq!(fs::read_dir(file.parent().unwrap()).unwrap().count(), 1);
    request(Default::default(), token).unwrap_err();
    assert_eq!(fs::read(&file).unwrap(), content);
    assert_eq!(fs::read_dir(&scratch).unwrap().count(), 1);
    assert_eq!(fs::read(&input).unwrap(), original);
}
