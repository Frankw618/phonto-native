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
            .and_then(|_| media::verify_mov(&output))
    };
    let result = match std::env::var("PHONTO_TEST_BITRATE_BPS").ok() {
        Some(rate) => super::transcode::with_test_bitrate(
            rate.parse().expect("positive integer bitrate"),
            encode,
        ),
        None => encode(),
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
fn offline_single_layer_output_is_retried_in_real_time_mode() {
    use super::edit::{EditInput, NormalizedEdit};
    // On this encoder the synthetic clip gets a single temporal layer from the
    // offline pipeline; the transcoder must retry in real-time mode so the
    // compatibility guard passes without any change to frames or timing.
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("motion.mp4");
    fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/motion-4s.mp4"),
    )
    .unwrap();
    let output = temp.path().join("layered.mov");
    let info = super::source::probe(&input).unwrap();
    let edit = NormalizedEdit::normalize(
        EditInput {
            start: Some(1.0),
            end: Some(3.0),
            speed: None,
            ..Default::default()
        },
        info.duration_seconds,
    )
    .unwrap();
    let progress = std::cell::RefCell::new(Vec::new());
    let report = super::transcode::transcode_edited(&input, &output, edit, &|fraction| {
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
    media::verify_mov(&output).unwrap();
    let report = media::layer_report(&output).unwrap().unwrap();
    assert!(
        report.vcl_counts[0] > 0 && report.vcl_counts[1..].iter().any(|&n| n > 0),
        "{report:?}"
    );
    let decoded = super::source::probe(&output).unwrap();
    assert!((decoded.duration_seconds - 2.0).abs() < 0.05, "{decoded:?}");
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
        transcode::transcode_edited(&input, &output, edit, &|_| {}).unwrap();
        // Some Apple encoder/OS combinations emit only base-layer frames for
        // synthetic inputs despite a two-layer VPS. This must remain rejected,
        // never silently counted as a native-wallpaper success.
        if let Err(error) = media::verify_mov(&output) {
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
