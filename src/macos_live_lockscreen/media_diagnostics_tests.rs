//! Source-media diagnostics regressions, independent of wallpaper validation.

use super::*;

fn diagnostic_fixture(name: &str) -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("tests/fixtures/media")
        .join(name)
}

#[test]
fn ordinary_main_and_main10_report_video_layers_with_or_without_audio() {
    for depth in [8, 10] {
        let plain = diagnostic_fixture(&format!("diagnostic-main{depth}.mp4"));
        let audio = diagnostic_fixture(&format!("diagnostic-main{depth}-audio.mp4"));
        let report = media::layer_report(&plain).unwrap().unwrap();
        let with_audio = media::layer_report(&audio).unwrap().unwrap();
        assert_eq!(report.vcl_counts, [12, 0, 0, 0, 0, 0, 0]);
        assert_eq!(with_audio.vcl_counts, report.vcl_counts);
        assert_eq!(with_audio.declared_layers, report.declared_layers);
        assert_eq!(with_audio.vps_layers, report.vps_layers);
        assert_eq!(report.vps_layers, [1]);
        for source in [&plain, &audio] {
            let info = super::super::source::probe(source).unwrap();
            assert!((info.nominal_fps - 12.0).abs() < 0.001);
            assert!((info.duration_seconds - 1.0).abs() < 0.001);
        }
        // An ordinary HEVC source is diagnosable while still being rejected
        // as a generated wallpaper: no profile/layer guard is relaxed.
        let error = media::verify_mov(&plain).unwrap_err();
        if depth == 8 {
            assert!(format!("{error:#}").contains("not HEVC Main10"));
        } else {
            assert!(format!("{error:#}").contains("at least two temporal layers"));
        }
    }
}

#[test]
fn fragmented_hevc_with_audio_has_the_same_video_sample_counts() {
    let plain = media::layer_report(&diagnostic_fixture("diagnostic-main10-audio.mp4"))
        .unwrap()
        .unwrap();
    let fragmented = media::layer_report(&diagnostic_fixture("diagnostic-main10-fragmented.mp4"))
        .unwrap()
        .unwrap();
    assert_eq!(fragmented.vcl_counts, plain.vcl_counts);
    assert_eq!(fragmented.vps_layers, plain.vps_layers);
}

#[test]
fn only_identified_non_hevc_video_returns_no_report() {
    assert!(
        media::layer_report(&diagnostic_fixture("motion-4s.mp4"))
            .unwrap()
            .is_none()
    );
    let directory = tempfile::tempdir().unwrap();
    assert!(media::layer_report(&directory.path().join("missing.mp4")).is_err());
    let invalid = directory.path().join("invalid.mp4");
    fs::write(&invalid, b"not a video container").unwrap();
    assert!(media::layer_report(&invalid).is_err());
}

#[test]
fn corrupted_hevc_sample_is_an_error_instead_of_non_hevc() {
    let directory = tempfile::tempdir().unwrap();
    let mut bytes = fs::read(diagnostic_fixture("diagnostic-main8.mp4")).unwrap();
    let payload = bytes.windows(4).position(|bytes| bytes == b"mdat").unwrap() + 4;
    bytes[payload..payload + 4].copy_from_slice(&u32::MAX.to_be_bytes());
    let corrupted = directory.path().join("corrupted.mp4");
    fs::write(&corrupted, bytes).unwrap();
    let error = media::layer_report(&corrupted).unwrap_err();
    assert!(
        format!("{error:#}").contains("invalid video sample NAL payload length"),
        "{error:#}"
    );
}
