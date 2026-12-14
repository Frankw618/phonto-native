//! Synthetic decoded-source precision and color regressions; no wallpaper state.
use super::source;
use objc2_core_foundation::{CFString, CFType};
use objc2_core_video::{
    CVPixelBufferGetBaseAddressOfPlane, CVPixelBufferGetBytesPerRowOfPlane,
    CVPixelBufferGetPixelFormatType, CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags,
    CVPixelBufferUnlockBaseAddress, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
};

#[test]
fn source_quality_preserves_ten_bit_gradient_and_low_bit_frame_changes() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("synthetic-10bit-pq.mp4");
    std::fs::write(
        &path,
        include_bytes!("../../tests/fixtures/media/source-quality-10bit-pq.mp4"),
    )
    .unwrap();
    let input = source::open_input(&path).unwrap();
    assert_eq!(input.info.quality.bit_depth, Some(10));
    assert_eq!(
        input.info.quality.color_primaries.as_deref(),
        Some("ITU_R_2020")
    );
    assert_eq!(
        input.info.quality.transfer_function.as_deref(),
        Some("SMPTE_ST_2084_PQ")
    );
    assert_eq!(
        input.info.quality.ycbcr_matrix.as_deref(),
        Some("ITU_R_2020")
    );
    assert!(unsafe { input.reader.startReading() }, "{:?}", unsafe {
        input.reader.error()
    });
    let mut frames = 0;
    while let Some(sample) = unsafe { input.track_output.copyNextSampleBuffer() } {
        let pixels = unsafe { sample.image_buffer() }.unwrap();
        let attached = pixels
            .attachments(objc2_core_video::CVAttachmentMode::ShouldPropagate)
            .unwrap();
        let attached = unsafe { attached.cast_unchecked::<CFString, CFType>() };
        for (key, expected) in [
            (
                unsafe { objc2_core_video::kCVImageBufferColorPrimariesKey },
                "ITU_R_2020",
            ),
            (
                unsafe { objc2_core_video::kCVImageBufferTransferFunctionKey },
                "SMPTE_ST_2084_PQ",
            ),
            (
                unsafe { objc2_core_video::kCVImageBufferYCbCrMatrixKey },
                "ITU_R_2020",
            ),
        ] {
            assert_eq!(
                attached
                    .get(key)
                    .and_then(|v| v.downcast_ref::<CFString>().map(|v| v.to_string()))
                    .as_deref(),
                Some(expected)
            );
        }
        assert_eq!(
            CVPixelBufferGetPixelFormatType(&pixels),
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            "10-bit sources must not first pass through 8-bit NV12"
        );
        assert_eq!(
            unsafe { CVPixelBufferLockBaseAddress(&pixels, CVPixelBufferLockFlags::ReadOnly) },
            0
        );
        let y = CVPixelBufferGetBaseAddressOfPlane(&pixels, 0).cast::<u8>();
        let row = CVPixelBufferGetBytesPerRowOfPlane(&pixels, 0);
        for x in [0, 1, 31, 63, 95] {
            let code = unsafe { y.add(row * 8 + x * 2).cast::<u16>().read_unaligned() } >> 6;
            assert_eq!(
                code,
                64 + x as u16 * 9 + frames,
                "luma precision at frame {frames}, x {x}"
            );
        }
        let uv = CVPixelBufferGetBaseAddressOfPlane(&pixels, 1).cast::<u16>();
        assert_eq!(unsafe { uv.read_unaligned() } >> 6, 448 + frames);
        assert_eq!(unsafe { uv.add(1).read_unaligned() } >> 6, 576 + frames);
        unsafe { CVPixelBufferUnlockBaseAddress(&pixels, CVPixelBufferLockFlags::ReadOnly) };
        frames += 1;
    }
    assert_eq!(frames, 4);
}

#[test]
fn source_quality_keeps_eight_bit_sources_on_nv12() {
    let root = tempfile::tempdir().unwrap();
    let path = root.path().join("synthetic-8bit-709.mp4");
    std::fs::write(
        &path,
        include_bytes!("../../tests/fixtures/media/source-quality-8bit-709.mp4"),
    )
    .unwrap();
    let input = source::open_input(&path).unwrap();
    assert_eq!(input.info.quality.bit_depth, Some(8));
    assert_eq!(
        input.info.quality.color_primaries.as_deref(),
        Some("ITU_R_709_2")
    );
    assert!(unsafe { input.reader.startReading() });
    let sample = unsafe { input.track_output.copyNextSampleBuffer() }.unwrap();
    let pixels = unsafe { sample.image_buffer() }.unwrap();
    assert_eq!(
        CVPixelBufferGetPixelFormatType(&pixels),
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    );
    unsafe { input.reader.cancelReading() };
}

#[test]
fn source_quality_invalid_avc_depth_is_unknown_without_overflow() {
    // SPS id 0, 4:2:0, an invalid 255-bit depth increment, chroma depth 0.
    let mut bits = String::from("1010");
    bits.push_str("00000000100000000");
    bits.push('1');
    while !bits.len().is_multiple_of(8) {
        bits.push('0');
    }
    let mut sps = vec![0x67, 110, 0, 40];
    for byte in bits.as_bytes().as_chunks::<8>().0 {
        sps.push(
            byte.iter()
                .fold(0, |value, &bit| (value << 1) | (bit - b'0')),
        );
    }
    let mut avcc = vec![1, 110, 0, 40, 0xff, 0xe1, 0, sps.len() as u8];
    avcc.extend(sps);
    assert_eq!(source::avc_configuration_bit_depth(&avcc), None);
}

#[test]
fn source_quality_uses_actual_codec_depth_fields_and_keeps_unknown_conservative() {
    let mut hvcc = vec![0; 23];
    hvcc[0] = 1;
    hvcc[1] = 2;
    hvcc[17] = 0xf8;
    hvcc[18] = 0xf8;
    assert_eq!(
        source::hevc_configuration_bit_depth(&hvcc),
        Some(8),
        "Main10 profile is not proof of ten-bit content"
    );
    hvcc[17] = 0xfa;
    hvcc[18] = 0xfa;
    assert_eq!(source::hevc_configuration_bit_depth(&hvcc), Some(10));
    assert_eq!(source::hevc_configuration_bit_depth(&hvcc[..18]), None);
    for (sps, depth) in [
        (vec![0x67, 110, 0, 40, 0xac], 8),
        (vec![0x67, 110, 0, 40, 0xa6, 0xc0], 10),
    ] {
        let mut avcc = vec![1, 110, 0, 40, 0xff, 0xe1, 0, sps.len() as u8];
        avcc.extend(sps);
        assert_eq!(source::avc_configuration_bit_depth(&avcc), Some(depth));
        assert_eq!(source::avc_configuration_bit_depth(&avcc[..8]), None);
    }
    for (header, depth) in [
        ([0x81, 0, 0x0c, 0], 8),
        ([0x81, 0, 0x4c, 0], 10),
        ([0x81, 0x40, 0x6c, 0], 12),
    ] {
        assert_eq!(source::av1_configuration_bit_depth(&header), Some(depth));
    }
    for invalid in [
        [0x80, 0, 0x0c, 0],
        [0x81, 0, 0x2c, 0],
        [0x81, 0, 0x0c, 1],
        [0x81, 0x60, 0x0c, 0],
        [0x81, 0x20, 0x5c, 0],
    ] {
        assert_eq!(source::av1_configuration_bit_depth(&invalid), None);
    }
    assert_eq!(
        source::SourceQuality::default().decoded_pixel_format(),
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    );
    assert_eq!(
        source::SourceQuality {
            bit_depth: Some(12),
            ..Default::default()
        }
        .decoded_pixel_format(),
        kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
    );
}

#[test]
fn hdr_declarations_must_survive_a_real_main10_transcode() {
    let _gpu = crate::macos_live_lockscreen::tests::frame_processor_test_guard();
    let temp = tempfile::tempdir().unwrap();
    let input = temp.path().join("test.mp4");
    let file = temp.path().join("output.mov");
    std::fs::write(
        &input,
        include_bytes!("../../tests/fixtures/media/source-quality-10bit-pq.mp4"),
    )
    .unwrap();
    let original = source::inspect(&input).unwrap();
    assert_eq!(
        original.info.quality.hdr_format(),
        Some(super::protocol::HdrFormat::Pq)
    );
    let report = super::transcode::transcode_inspected(
        &original,
        &file,
        super::edit::NormalizedEdit::full(),
        &|_| {},
    )
    .unwrap();
    super::media::verify_output(&file, Some(&report)).unwrap();
    let mut changed = source::inspect(&file).unwrap().info.quality;
    assert!(original.info.quality.matches_hdr(&changed));
    changed.transfer_function = Some("ITU_R_709_2".into());
    assert!(!original.info.quality.matches_hdr(&changed));
    let mut hlg = original.info.quality.clone();
    hlg.transfer_function = Some("ITU_R_2100_HLG".into());
    assert_eq!(hlg.hdr_format(), Some(super::protocol::HdrFormat::Hlg));
    let mut wrong = hlg.clone();
    wrong.bit_depth = Some(8);
    assert!(!hlg.matches_hdr(&wrong));
    wrong = hlg.clone();
    hlg.content_light_level = Some(vec![0, 1, 0, 2]);
    wrong.content_light_level = None;
    assert!(!hlg.matches_hdr(&wrong));
}

#[test]
fn hdr_wide_color_unknown_depth_and_full_range_never_overlap_reference_submission() {
    let sdr = source::SourceQuality {
        bit_depth: Some(8),
        full_range: Some(false),
        color_primaries: Some("ITU_R_709_2".into()),
        transfer_function: Some("ITU_R_709_2".into()),
        ycbcr_matrix: Some("ITU_R_709_2".into()),
        ..Default::default()
    };
    assert!(sdr.can_submit_original_first());
    for other in [
        source::SourceQuality {
            bit_depth: None,
            ..sdr.clone()
        },
        source::SourceQuality {
            bit_depth: Some(10),
            ..sdr.clone()
        },
        source::SourceQuality {
            full_range: Some(true),
            ..sdr.clone()
        },
        source::SourceQuality {
            color_primaries: Some("P3_D65".into()),
            ..sdr.clone()
        },
        source::SourceQuality {
            transfer_function: Some("SMPTE_ST_2084_PQ".into()),
            ..sdr.clone()
        },
        source::SourceQuality {
            transfer_function: Some("ITU_R_2100_HLG".into()),
            ..sdr.clone()
        },
        source::SourceQuality {
            mastering_display: Some(vec![0; 24]),
            ..sdr.clone()
        },
        source::SourceQuality {
            icc_profile: Some(vec![1]),
            ..sdr.clone()
        },
        source::SourceQuality {
            fast_incompatible: true,
            ..sdr.clone()
        },
    ] {
        assert!(!other.can_submit_original_first());
    }
}
