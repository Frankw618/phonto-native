//! Range regressions using neutral synthetic SDR patches, not HDR visual tests.

use super::{edit::NormalizedEdit, source, transcode};
use objc2_av_foundation::AVAssetReaderStatus;
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddressOfPlane, CVPixelBufferGetBytesPerRowOfPlane,
    CVPixelBufferGetHeightOfPlane, CVPixelBufferGetPixelFormatType, CVPixelBufferGetWidthOfPlane,
    CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags, CVPixelBufferUnlockBaseAddress,
    kCVPixelFormatType_64RGBAHalf, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
};
use std::path::Path;

struct PixelReadLock<'a>(&'a CVPixelBuffer);
impl Drop for PixelReadLock<'_> {
    fn drop(&mut self) {
        unsafe { CVPixelBufferUnlockBaseAddress(self.0, CVPixelBufferLockFlags::ReadOnly) };
    }
}

/// Decode both sides into the same explicit 10-bit video-range representation.
/// Compare patch interiors to avoid chroma filtering/edge ringing affecting
/// the measurement; normalize Y=64...940 to 0...1 without clamping errors away.
fn normalized_patch_means(path: &Path) -> Vec<[f64; 3]> {
    let input =
        source::open_input_as(path, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange).unwrap();
    assert!(unsafe { input.reader.startReading() }, "{:?}", unsafe {
        input.reader.error()
    });
    let mut frames = Vec::new();
    while let Some(sample) = unsafe { input.track_output.copyNextSampleBuffer() } {
        let Some(pixels) = (unsafe { sample.image_buffer() }) else {
            continue;
        };
        assert_eq!(
            CVPixelBufferGetPixelFormatType(&pixels),
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        );
        assert_eq!(CVPixelBufferGetWidthOfPlane(&pixels, 0), 192);
        assert_eq!(CVPixelBufferGetHeightOfPlane(&pixels, 0), 64);
        assert_eq!(
            unsafe { CVPixelBufferLockBaseAddress(&pixels, CVPixelBufferLockFlags::ReadOnly) },
            0
        );
        let _read_lock = PixelReadLock(&pixels);
        let base = CVPixelBufferGetBaseAddressOfPlane(&pixels, 0).cast::<u8>();
        assert!(!base.is_null());
        let stride = CVPixelBufferGetBytesPerRowOfPlane(&pixels, 0);
        let means = [32usize, 96, 160].map(|center| {
            let mut sum = 0u64;
            for y in 24..40 {
                for x in (center - 8)..(center + 8) {
                    let code =
                        unsafe { base.add(y * stride + x * 2).cast::<u16>().read_unaligned() } >> 6;
                    sum += u64::from(code);
                }
            }
            (sum as f64 / 256.0 - 64.0) / 876.0
        });
        frames.push(means);
    }
    assert_eq!(
        unsafe { input.reader.status() },
        AVAssetReaderStatus::Completed
    );
    frames
}

#[test]
fn full_and_video_range_keep_patch_levels_through_yuv_and_rgba_half_encoding() {
    let root = tempfile::tempdir().unwrap();
    for (range, bytes, expected, full_range) in [
        (
            "video",
            include_bytes!("../../tests/fixtures/media/color-range-10bit-video.mp4").as_slice(),
            [0.0, 0.5, 1.0],
            false,
        ),
        (
            "full",
            include_bytes!("../../tests/fixtures/media/color-range-10bit-full.mp4").as_slice(),
            [0.0, 512.0 / 1023.0, 1.0],
            true,
        ),
    ] {
        let input = root.path().join(format!("{range}.mp4"));
        std::fs::write(&input, bytes).unwrap();
        let info = source::probe(&input).unwrap();
        assert_eq!(info.quality.full_range == Some(true), full_range);
        let original = normalized_patch_means(&input);
        assert_eq!(original.len(), 24);
        for (frame, means) in original.iter().enumerate() {
            for (patch, (&actual, expected)) in means.iter().zip(expected).enumerate() {
                assert!(
                    (actual - expected).abs() <= 0.005,
                    "source {range}, frame {frame}, patch {patch}: {actual} vs {expected}"
                );
            }
        }
        for rgba_half in [false, true] {
            let route = if rgba_half { "rgba-half" } else { "yuv" };
            let output = root.path().join(format!("{range}-{route}.mov"));
            let encode =
                || transcode::transcode_edited(&input, &output, NormalizedEdit::full(), &|_| {});
            let report = if rgba_half {
                transcode::with_test_decode_format(kCVPixelFormatType_64RGBAHalf, encode)
            } else {
                encode()
            }
            .unwrap();
            assert_eq!(report.frames, original.len());
            let encoded = normalized_patch_means(&output);
            assert_eq!(encoded.len(), original.len(), "{range}, {route}");
            let mut maximum_errors = [0.0_f64; 3];
            for (frame, (actual, expected)) in encoded.iter().zip(&original).enumerate() {
                for (patch, (&actual, &expected)) in actual.iter().zip(expected).enumerate() {
                    maximum_errors[patch] = maximum_errors[patch].max((actual - expected).abs());
                    assert!(
                        (actual - expected).abs() <= 0.01,
                        "{range}, {route}, frame {frame}, patch {patch}: {actual} vs {expected}"
                    );
                }
            }
            eprintln!(
                "color-range {range}, {route}: normalized maximum patch errors {maximum_errors:?}"
            );
        }
    }
}
