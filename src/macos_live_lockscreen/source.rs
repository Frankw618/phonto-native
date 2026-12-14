//! Read-only media metadata and decoded-frame source shared by probe and encoding.
//! Times are relative to the first video track; its original rational time base
//! and display transform are retained for downstream consumers.
use anyhow::{Context, Result, anyhow};
use objc2::{rc::Retained, runtime::AnyObject};
use objc2_av_foundation::{
    AVAssetReader, AVAssetReaderStatus, AVAssetReaderTrackOutput, AVAssetTrack, AVMediaTypeVideo,
    AVURLAsset, AVVideoAllowWideColorKey,
};
use objc2_core_foundation::{
    CFBoolean, CFData, CFDictionary, CFNumber, CFString, CFType, CGAffineTransform,
};
use objc2_core_media::{
    CMFormatDescription, CMTime, kCMFormatDescriptionExtension_BitsPerComponent,
    kCMFormatDescriptionExtension_ColorPrimaries,
    kCMFormatDescriptionExtension_ContentLightLevelInfo,
    kCMFormatDescriptionExtension_FullRangeVideo, kCMFormatDescriptionExtension_GammaLevel,
    kCMFormatDescriptionExtension_ICCProfile,
    kCMFormatDescriptionExtension_MasteringDisplayColorVolume,
    kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms,
    kCMFormatDescriptionExtension_TransferFunction, kCMFormatDescriptionExtension_YCbCrMatrix,
};
use objc2_core_video::{
    kCVPixelBufferPixelFormatTypeKey, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
};
use objc2_foundation::{NSDictionary, NSNumber, NSString, NSURL};
use std::{
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

// The reader's samples are retained and treated as immutable. Avoid a second
// decoded surface for the same picture. Only owned output buffers are modified.
const COPY_SAMPLE_DATA: bool = false;

pub(super) fn copy_sample_data() -> bool {
    #[cfg(test)]
    if let Ok(value) = std::env::var("PHONTO_BENCH_COPY_SAMPLES") {
        match value.as_str() {
            "true" => return true,
            "false" => return false,
            _ => {}
        }
    }
    COPY_SAMPLE_DATA
}

#[derive(Clone, Debug)]
pub(super) struct SourceInfo {
    pub quality: SourceQuality,
    pub duration_seconds: f64,
    pub nominal_fps: f64,
    pub width: i32,
    pub height: i32,
    pub display_width: i32,
    pub display_height: i32,
    pub track_start_seconds: f64,
    pub track_start_time: CMTime,
    pub duration_time: CMTime,
    pub transform: CGAffineTransform,
}

/// Source declarations, not a claim of lossless output or complete HDR support.
/// Unknown depth uses a 10-bit decode surface conservatively. Sources above
/// ten bits still meet the existing Main10 output ceiling without an 8-bit step.
#[derive(Clone, Debug, Default, PartialEq)]
pub(super) struct SourceQuality {
    pub bit_depth: Option<u8>,
    /// A conflicting or unknown description cannot become eligible simply
    /// because merged metadata no longer has an agreed HDR or range value.
    pub fast_incompatible: bool,
    pub pixel_aspect: Option<[i32; 2]>,
    pub color_primaries: Option<String>,
    pub transfer_function: Option<String>,
    pub ycbcr_matrix: Option<String>,
    pub full_range: Option<bool>,
    pub mastering_display: Option<Vec<u8>>,
    pub content_light_level: Option<Vec<u8>>,
    pub icc_profile: Option<Vec<u8>>,
    pub gamma_level: Option<f64>,
}

impl SourceQuality {
    pub(super) fn hdr_format(&self) -> Option<super::protocol::HdrFormat> {
        use super::protocol::HdrFormat;
        match self.transfer_function.as_deref() {
            Some(value) if value.contains("2084") => Some(HdrFormat::Pq),
            Some(value) if value.contains("HLG") => Some(HdrFormat::Hlg),
            _ if self.mastering_display.is_some() || self.content_light_level.is_some() => {
                Some(HdrFormat::Static)
            }
            _ => None,
        }
    }

    /// Only compare facts the source actually declared. A Main10 profile alone
    /// does not prove that an HDR curve or its static display metadata survived.
    pub(super) fn matches_hdr(&self, output: &Self) -> bool {
        let equal = |v: &Option<String>, actual: &Option<String>| v.is_none() || v == actual;
        self.hdr_format().is_none()
            || (output.bit_depth == Some(10)
                && equal(&self.transfer_function, &output.transfer_function)
                && equal(&self.color_primaries, &output.color_primaries)
                && equal(&self.ycbcr_matrix, &output.ycbcr_matrix)
                && (self.mastering_display.is_none()
                    || self.mastering_display == output.mastering_display)
                && (self.content_light_level.is_none()
                    || self.content_light_level == output.content_light_level))
    }

    pub(super) fn verify_hdr(&self, path: &Path) -> Result<()> {
        if self.hdr_format().is_none() {
            return Ok(());
        }
        let (_asset, track) = open_video_track(path)?;
        if !self.matches_hdr(&track_format(&track).0) {
            return Err(super::protocol::failure_detailed(
                super::protocol::ErrorCode::ValidationFailed,
                "The staged MOV does not match the declared HDR metadata",
                super::protocol::UserDetail::new(
                    "backend.detail.hdr_changed",
                    "The output lost HDR information. No wallpaper was added.",
                ),
            ));
        }
        Ok(())
    }

    /// Overlapping compression with conversion can change brightness on
    /// HDR references, even when the metadata is intact. Admit only tested
    /// SDR signal families. Other inputs retain conversion-first submission.
    pub(super) fn can_submit_original_first(&self) -> bool {
        self.can_use_fast_scaler()
            && self.bit_depth == Some(8)
            && self.icc_profile.is_none()
            && self.gamma_level.is_none()
            && [
                self.transfer_function.as_deref(),
                self.color_primaries.as_deref(),
                self.ycbcr_matrix.as_deref(),
            ]
            .iter()
            .all(|tag| matches!(tag, None | Some("ITU_R_709_2")))
    }

    pub(super) fn can_use_fast_scaler(&self) -> bool {
        !self.fast_incompatible
            && self.bit_depth.is_some_and(|v| v <= 8)
            && self.full_range != Some(true)
            && self.mastering_display.is_none()
            && self.content_light_level.is_none()
            && !self
                .transfer_function
                .as_deref()
                .is_some_and(|v| v.contains("2084") || v.contains("HLG"))
    }

    pub fn decoded_pixel_format(&self) -> u32 {
        match (
            self.bit_depth.is_some_and(|depth| depth <= 8),
            self.full_range == Some(true),
        ) {
            (true, false) => kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            (true, true) => kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            (false, false) => kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            (false, true) => kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
        }
    }
}

fn format_quality(description: &CMFormatDescription) -> SourceQuality {
    let Some(extensions) = (unsafe { description.extensions() }) else {
        return SourceQuality::default();
    };
    // Core Media format extensions have CFString keys and property-list values.
    let extensions = unsafe { extensions.cast_unchecked::<CFString, CFType>() };
    let text = |key: &CFString| {
        extensions
            .get(key)
            .and_then(|v| v.downcast_ref::<CFString>().map(|v| v.to_string()))
    };
    let data = |key: &CFString| {
        extensions
            .get(key)
            .and_then(|v| v.downcast_ref::<CFData>().map(|v| v.to_vec()))
    };
    let bit_depth = extensions
        .get(unsafe { kCMFormatDescriptionExtension_BitsPerComponent })
        .and_then(|v| v.downcast_ref::<CFNumber>().and_then(CFNumber::as_i32))
        .filter(|v| (1..=64).contains(v))
        .map(|v| v as u8)
        .or_else(|| {
            let atoms_value = extensions
                .get(unsafe { kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms })?;
            let atoms = atoms_value.downcast_ref::<CFDictionary>()?;
            let atoms = unsafe { atoms.cast_unchecked::<CFString, CFType>() };
            if let Some(value) = atoms.get(&CFString::from_str("hvcC")) {
                return hevc_configuration_bit_depth(&value.downcast_ref::<CFData>()?.to_vec());
            }
            if let Some(value) = atoms.get(&CFString::from_str("avcC")) {
                return avc_configuration_bit_depth(&value.downcast_ref::<CFData>()?.to_vec());
            }
            let value = atoms.get(&CFString::from_str("av1C"))?;
            av1_configuration_bit_depth(&value.downcast_ref::<CFData>()?.to_vec())
        });
    use objc2_core_media::{
        kCMFormatDescriptionExtension_PixelAspectRatio,
        kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as H,
        kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as V,
    };
    let pixel_aspect = extensions
        .get(unsafe { kCMFormatDescriptionExtension_PixelAspectRatio })
        .and_then(|value| {
            let dict = value.downcast_ref::<CFDictionary>()?;
            let dict = unsafe { dict.cast_unchecked::<CFString, CFType>() };
            let number = |key: &CFString| {
                dict.get(key)?
                    .downcast_ref::<CFNumber>()?
                    .as_i32()
                    .filter(|i| *i > 0)
            };
            Some([number(unsafe { H })?, number(unsafe { V })?])
        });
    SourceQuality {
        bit_depth,
        fast_incompatible: false,
        pixel_aspect,
        color_primaries: text(unsafe { kCMFormatDescriptionExtension_ColorPrimaries }),
        transfer_function: text(unsafe { kCMFormatDescriptionExtension_TransferFunction }),
        ycbcr_matrix: text(unsafe { kCMFormatDescriptionExtension_YCbCrMatrix }),
        full_range: extensions
            .get(unsafe { kCMFormatDescriptionExtension_FullRangeVideo })
            .and_then(|v| v.downcast_ref::<CFBoolean>().map(CFBoolean::value)),
        mastering_display: data(unsafe {
            kCMFormatDescriptionExtension_MasteringDisplayColorVolume
        }),
        content_light_level: data(unsafe { kCMFormatDescriptionExtension_ContentLightLevelInfo }),
        icc_profile: data(unsafe { kCMFormatDescriptionExtension_ICCProfile }),
        gamma_level: extensions
            .get(unsafe { kCMFormatDescriptionExtension_GammaLevel })
            .and_then(|v| v.downcast_ref::<CFNumber>().and_then(CFNumber::as_f64))
            .filter(|v| v.is_finite()),
    }
}

/// hvcC records actual component depths independently of the allowed profile.
/// A Main10 profile may contain 8-bit samples; it is never depth evidence itself.
pub(super) fn hevc_configuration_bit_depth(bytes: &[u8]) -> Option<u8> {
    if bytes.len() < 23 || bytes[0] != 1 || bytes[17] & 0xf8 != 0xf8 || bytes[18] & 0xf8 != 0xf8 {
        return None;
    }
    Some(8 + (bytes[17] & 7).max(bytes[18] & 7))
}

/// Read the H.264 SPS syntax when Core Media omits BitsPerComponent. High10
/// permits eight-bit samples too, so its name alone cannot choose the depth.
pub(super) fn avc_configuration_bit_depth(bytes: &[u8]) -> Option<u8> {
    if bytes.len() < 7 || bytes[0] != 1 {
        return None;
    }
    let count = bytes[5] & 31;
    if count == 0 {
        return None;
    }
    let mut offset = 6;
    let mut depth = 0;
    for _ in 0..count {
        let length = usize::from(u16::from_be_bytes(
            bytes.get(offset..offset + 2)?.try_into().ok()?,
        ));
        offset += 2;
        let nal = bytes.get(offset..offset.checked_add(length)?)?;
        depth = depth.max(avc_sps_bit_depth(nal)?);
        offset += length;
    }
    Some(depth)
}

/// av1C high_bitdepth/twelve_bit are actual sequence declarations. Profile
/// merely constrains valid combinations; it never supplies the selected depth.
pub(super) fn av1_configuration_bit_depth(bytes: &[u8]) -> Option<u8> {
    if bytes.len() < 4
        || bytes[0] != 0x81
        || bytes[3] & 0xe0 != 0
        || (bytes[3] & 0x10 == 0 && bytes[3] & 0x0f != 0)
    {
        return None;
    }
    let profile = bytes[1] >> 5;
    let high = bytes[2] & 0x40 != 0;
    let twelve = bytes[2] & 0x20 != 0;
    let mono = bytes[2] & 0x10 != 0;
    let x = bytes[2] & 8 != 0;
    let y = bytes[2] & 4 != 0;
    let position = bytes[2] & 3;
    if profile > 2
        || (twelve && (!high || profile != 2))
        || (!x && y)
        || position == 3
        || (mono && (profile == 1 || !x || !y || position != 0))
        || (!mono
            && ((profile == 0 && (!x || !y))
                || (profile == 1 && (x || y))
                || (profile == 2 && !twelve && (!x || y))))
        || ((!x || !y) && position != 0)
    {
        return None;
    }
    Some(if twelve {
        12
    } else if high {
        10
    } else {
        8
    })
}

fn avc_sps_bit_depth(nal: &[u8]) -> Option<u8> {
    if nal.first()? & 31 != 7 {
        return None;
    }
    let mut rbsp = Vec::with_capacity(nal.len());
    let mut zeros = 0;
    for (index, &byte) in nal.iter().enumerate().skip(1) {
        if zeros >= 2 && byte == 3 {
            if *nal.get(index + 1)? > 3 {
                return None;
            }
            zeros = 0;
            continue;
        }
        rbsp.push(byte);
        zeros = if byte == 0 { zeros + 1 } else { 0 };
    }
    let profile = *rbsp.first()?;
    if [66, 77, 88].contains(&profile) {
        // These SPS variants have no bit-depth fields: their syntax fixes 8.
        return (rbsp.len() >= 4).then_some(8);
    }
    if ![100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(&profile) {
        return None;
    }
    let mut position = 24;
    let bit = |position: &mut usize| -> Option<u32> {
        let byte = *rbsp.get(*position / 8)?;
        let value = u32::from((byte >> (7 - *position % 8)) & 1);
        *position += 1;
        Some(value)
    };
    let ue = |position: &mut usize| -> Option<u32> {
        let mut zeros = 0;
        while bit(position)? == 0 {
            zeros += 1;
            if zeros > 15 {
                return None;
            }
        }
        let mut value = 1_u32;
        for _ in 0..zeros {
            value = (value << 1) | bit(position)?;
        }
        Some(value - 1)
    };
    ue(&mut position)?; // seq_parameter_set_id
    let chroma = ue(&mut position)?;
    if chroma > 3 {
        return None;
    }
    if chroma == 3 {
        bit(&mut position)?;
    }
    let luma = ue(&mut position)?;
    let chroma_depth = ue(&mut position)?;
    let depth = luma.max(chroma_depth);
    (depth <= 8).then(|| 8 + depth as u8)
}

fn track_format(track: &AVAssetTrack) -> (SourceQuality, Option<(i32, i32)>) {
    let descriptions = unsafe { track.formatDescriptions() };
    let mut raster = None;
    let mut qualities = (0..descriptions.count()).filter_map(|index| {
        let description = descriptions.objectAtIndex(index);
        // AVAssetTrack guarantees CMFormatDescription objects in this array.
        let value: &CFType = unsafe { &*((&*description as *const AnyObject).cast::<CFType>()) };
        value.downcast_ref::<CMFormatDescription>().map(|format| {
            if raster.is_none() {
                let size =
                    unsafe { objc2_core_media::CMVideoFormatDescriptionGetDimensions(format) };
                if size.width > 0 && size.height > 0 {
                    raster = Some((size.width, size.height))
                }
            }
            format_quality(format)
        })
    });
    let Some(mut quality) = qualities.next() else {
        return (SourceQuality::default(), None);
    };
    for next in qualities {
        quality.fast_incompatible = !quality.can_use_fast_scaler() || !next.can_use_fast_scaler();
        quality.bit_depth = quality.bit_depth.zip(next.bit_depth).map(|(a, b)| a.max(b));
        macro_rules! shared {
            ($field:ident) => {
                if quality.$field != next.$field {
                    quality.$field = None;
                }
            };
        }
        shared!(pixel_aspect);
        shared!(color_primaries);
        shared!(transfer_function);
        shared!(ycbcr_matrix);
        shared!(full_range);
        shared!(mastering_display);
        shared!(content_light_level);
        shared!(icc_profile);
        shared!(gamma_level);
    }
    (quality, raster)
}

pub(super) struct VideoInput {
    pub info: SourceInfo,
    pub reader: Retained<AVAssetReader>,
    pub track_output: Retained<AVAssetReaderTrackOutput>,
}

/// One operation's metadata/track inspection, pinned to an open source file.
/// Readers may be recreated without rescanning timing; this is never a
/// persistent path cache and every pass must finish with `verify`.
pub(super) struct InspectedSource {
    pub info: SourceInfo,
    asset: Retained<AVURLAsset>,
    track: Retained<AVAssetTrack>,
    path: PathBuf,
    guard: FileGuard,
}

impl InspectedSource {
    /// Bind a confirmation to the inspected file without exposing file-system
    /// identifiers or changing the historical path/edit-based wallpaper UUID.
    pub fn confirmation_token(&self) -> String {
        let bytes = self.guard.identity.map(u64::to_le_bytes).concat();
        uuid::Uuid::new_v5(&uuid::Uuid::NAMESPACE_OID, &bytes).to_string()
    }

    pub fn verify(&self) -> Result<()> {
        self.guard.verify(&self.path)
    }

    pub fn open_input(&self) -> Result<VideoInput> {
        self.open_input_as(self.info.quality.decoded_pixel_format())
    }

    pub fn open_input_as(&self, pixel_format: u32) -> Result<VideoInput> {
        self.verify()?;
        let input = decoded_input(self, pixel_format)?;
        self.verify()?;
        Ok(input)
    }
}

pub(super) struct FileGuard {
    file: std::fs::File,
    identity: [u64; 8],
}

impl FileGuard {
    fn identity(metadata: &std::fs::Metadata) -> Result<[u64; 8]> {
        anyhow::ensure!(metadata.is_file(), "source video is not a regular file");
        Ok([
            metadata.dev(),
            metadata.ino(),
            metadata.len(),
            metadata.nlink(),
            metadata.mtime() as u64,
            metadata.mtime_nsec() as u64,
            metadata.ctime() as u64,
            metadata.ctime_nsec() as u64,
        ])
    }

    pub(super) fn capture(path: &Path) -> Result<Self> {
        let file = std::fs::File::open(path).map_err(|error| {
            super::protocol::tag(error.into(), super::protocol::ErrorCode::InvalidInput)
        })?;
        let guard = Self {
            identity: Self::identity(&file.metadata()?)?,
            file,
        };
        guard.verify(path)?;
        Ok(guard)
    }

    pub(super) fn verify(&self, path: &Path) -> Result<()> {
        let unchanged = self
            .file
            .metadata()
            .ok()
            .and_then(|m| Self::identity(&m).ok())
            == Some(self.identity)
            && std::fs::metadata(path)
                .ok()
                .and_then(|m| Self::identity(&m).ok())
                == Some(self.identity);
        if !unchanged {
            return Err(invalid_input(
                "source video identity changed while processing",
                super::protocol::UserDetail::new(
                    "backend.detail.source_changed",
                    "The source video changed during processing. Import it again after the file has finished updating.",
                ),
            ));
        }
        Ok(())
    }
}

pub(super) fn inspect(input: &Path) -> Result<InspectedSource> {
    inspect_with_count(input, None).map(|(source, _)| source)
}

/// Counting uses the same compressed-sample scan as track inspection. Avoid
/// retaining a second timing ledger for a probe or changing encoder cadence.
pub(super) fn inspect_with_count(
    input: &Path,
    edit: Option<super::edit::EditInput>,
) -> Result<(InspectedSource, Option<usize>)> {
    let guard = FileGuard::capture(input)?;
    let (asset, track) = open_video_track(input)?;
    let (info, count) = inspect_source(&asset, &track, edit)?;
    guard.verify(input)?;
    Ok((
        InspectedSource {
            info,
            asset,
            track,
            path: input.to_owned(),
            guard,
        },
        count,
    ))
}

#[cfg(test)]
thread_local! { pub(super) static INSPECTION_COUNT: std::cell::Cell<usize> = const { std::cell::Cell::new(0) }; }

#[cfg(test)]
pub(super) fn probe(input: &Path) -> Result<SourceInfo> {
    Ok(inspect(input)?.info)
}

fn invalid_input(message: impl Into<String>, detail: super::protocol::UserDetail) -> anyhow::Error {
    super::protocol::failure_detailed(
        crate::macos_live_lockscreen::protocol::ErrorCode::InvalidInput,
        message,
        detail,
    )
}

/// Open the same first video track for metadata, decoded frames and compressed
/// diagnostics. Other tracks must never be mistaken for video sample data.
fn open_video_track(input: &Path) -> Result<(Retained<AVURLAsset>, Retained<AVAssetTrack>)> {
    let input_ns = NSString::from_str(&input.to_string_lossy());
    let url_in = NSURL::fileURLWithPath(&input_ns);
    let asset = unsafe { AVURLAsset::URLAssetWithURL_options(&url_in, None) };

    let media_type =
        unsafe { AVMediaTypeVideo }.context("AVMediaTypeVideo constant unavailable")?;
    #[allow(deprecated)]
    let tracks = unsafe { asset.tracksWithMediaType(media_type) };
    let track = tracks.firstObject().ok_or_else(|| {
        invalid_input(
            format!(
                "AVFoundation found no readable video track in {}. Check that this is an actual video file, not an encrypted wallpaper download or cache renamed to .mov",
                input.display()
            ),
            super::protocol::UserDetail::new("backend.detail.missing_video_track", "No readable video track was found. Make sure this is a video file, rather than a download cache or encrypted file with a renamed extension."),
        )
    })?;
    Ok((asset, track))
}

fn inspect_source(
    asset: &AVURLAsset,
    track: &AVAssetTrack,
    edit: Option<super::edit::EditInput>,
) -> Result<(SourceInfo, Option<usize>)> {
    #[cfg(test)]
    INSPECTION_COUNT.set(INSPECTION_COUNT.get() + 1);
    let size = unsafe { track.naturalSize() };
    // naturalSize is presentation geometry, including non-square pixels.
    // VTFrameProcessor needs the actual coded dimensions of decoded surfaces.
    let (quality, raster) = track_format(track);
    let (width, height) = raster.unwrap_or((size.width as i32, size.height as i32));
    let mut source_fps = unsafe { track.nominalFrameRate() } as f64;
    if !source_fps.is_finite() || source_fps <= 0.0 {
        return Err(invalid_input(
            "source video has no usable nominal frame rate; cannot configure temporal layers safely",
            super::protocol::UserDetail::new(
                "backend.detail.invalid_source_frame_rate",
                "The video has no usable frame rate information, so temporal layers cannot be configured safely. Try another video or remux it with another tool first.",
            ),
        ));
    }
    let range = unsafe { track.timeRange() };
    super::analysis_control::checkpoint()?;
    let mut duration_time = range.duration;
    // Fragmented files can declare a longer track than their samples cover
    // (AVFoundation then reports roughly twice the real length). The samples
    // decide, so edits, identity and timing never reach into empty time.
    let mut count = None;
    if let Some(scan) = sample_span(asset, track, range.start, source_fps, edit) {
        count = scan.selected;
        let claimed = unsafe { duration_time.seconds() };
        let actual = unsafe { scan.span.seconds() };
        if actual.is_finite() && actual > 0.0 && claimed - actual > 1.5 / source_fps {
            log::debug!("track declares {claimed}s but samples end at {actual}s");
            duration_time = scan.span;
        }
        // The header's nominal rate is derived from that duration, so it is
        // just as wrong; the samples' own cadence wins when they disagree.
        if scan.frames >= 2
            && scan.fps.is_finite()
            && scan.fps > 0.0
            && (scan.fps - source_fps).abs() > 0.1 * scan.fps
        {
            log::debug!(
                "header says {source_fps} fps but samples run at {} fps",
                scan.fps
            );
            source_fps = scan.fps;
        }
    }
    super::analysis_control::checkpoint()?;
    let duration_seconds = unsafe { duration_time.seconds() };
    let track_start_seconds = unsafe { range.start.seconds() };
    let transform = unsafe { track.preferredTransform() };
    if !duration_seconds.is_finite() || duration_seconds <= 0.0 || !track_start_seconds.is_finite()
    {
        return Err(invalid_input(
            "video track has no finite duration and start time",
            super::protocol::UserDetail::new(
                "backend.detail.invalid_source_timing",
                "The video track has an invalid duration or start time.",
            ),
        ));
    }
    let display_width = (transform.a * size.width).abs() + (transform.c * size.height).abs();
    let display_height = (transform.b * size.width).abs() + (transform.d * size.height).abs();
    if width <= 0
        || height <= 0
        || display_width <= 0.0
        || display_height <= 0.0
        || ![
            transform.a,
            transform.b,
            transform.c,
            transform.d,
            transform.tx,
            transform.ty,
            display_width,
            display_height,
        ]
        .iter()
        .all(|v| v.is_finite())
    {
        return Err(invalid_input(
            "video track has invalid dimensions or display transform",
            super::protocol::UserDetail::new(
                "backend.detail.invalid_source_geometry",
                "The video track has invalid dimensions or display orientation information.",
            ),
        ));
    }
    let info = SourceInfo {
        quality,
        duration_seconds,
        nominal_fps: source_fps,
        width,
        height,
        display_width: display_width.round() as i32,
        display_height: display_height.round() as i32,
        track_start_seconds,
        track_start_time: range.start,
        duration_time,
        transform,
    };
    log::debug!("source: {width}x{height} at {source_fps} fps");

    Ok((info, count))
}

pub(super) struct CompressedVideoInput {
    pub reader: Retained<AVAssetReader>,
    pub output: Retained<AVAssetReaderTrackOutput>,
}

impl Drop for CompressedVideoInput {
    fn drop(&mut self) {
        // This reader only reads source samples; early format detection or an
        // error should release its resources without waiting for another read.
        if unsafe { self.reader.status() } == AVAssetReaderStatus::Reading {
            unsafe { self.reader.cancelReading() };
        }
    }
}

/// Read compressed samples from the first video track without decoding or
/// requiring wallpaper-compatible timing/profile metadata.
pub(super) fn open_compressed_input(input: &Path) -> Result<CompressedVideoInput> {
    let (asset, track) = open_video_track(input)?;
    let reader = unsafe { AVAssetReader::assetReaderWithAsset_error(&asset) }
        .map_err(|e| anyhow!("compressed video reader init failed: {e:?}"))?;
    let output = unsafe {
        AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(&track, None)
    };
    unsafe { output.setAlwaysCopiesSampleData(false) };
    anyhow::ensure!(
        unsafe { reader.canAddOutput(&output) },
        "compressed video reader cannot attach the selected track"
    );
    unsafe { reader.addOutput(&output) };
    Ok(CompressedVideoInput { reader, output })
}

struct SampleScan {
    /// Time from the track start to the end of the last contiguous sample.
    span: CMTime,
    frames: usize,
    selected: Option<usize>,
    /// Presentation cadence excluding the duration of the final hold.
    fps: f64,
}

/// Sample timing read without decoding. `None` when the track cannot be
/// scanned; callers then trust the header.
///
/// Samples are walked in presentation order and the span stops at the first
/// gap longer than a second: a fragmented file can hand the reader stray
/// samples timed far beyond its real content, and those must not stretch it.
fn sample_span(
    asset: &AVURLAsset,
    track: &AVAssetTrack,
    start: CMTime,
    source_fps: f64,
    edit: Option<super::edit::EditInput>,
) -> Option<SampleScan> {
    let reader = unsafe { AVAssetReader::assetReaderWithAsset_error(asset) }.ok()?;
    let output = unsafe {
        AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(track, None)
    };
    unsafe { output.setAlwaysCopiesSampleData(false) };
    unsafe { reader.addOutput(&output) };
    if !unsafe { reader.startReading() } {
        return None;
    }
    let nominal = unsafe { CMTime::new(1, source_fps.round().max(1.0) as i32) };
    let mut samples: Vec<(f64, f64, CMTime)> = Vec::new();
    while let Some(sample) = unsafe { output.copyNextSampleBuffer() } {
        super::analysis_control::checkpoint().ok()?;
        // Empty edit/event buffers carry no video frames and must not affect
        // the sample cadence or extend the last real frame's span.
        if unsafe { sample.num_samples() } == 0 {
            continue;
        }
        let pts = unsafe { sample.presentation_time_stamp() };
        let pts_seconds = unsafe { pts.seconds() };
        if !pts_seconds.is_finite() {
            continue;
        }
        let duration = unsafe { sample.duration() };
        let duration =
            if unsafe { duration.seconds() }.is_finite() && unsafe { duration.seconds() } > 0.0 {
                duration
            } else {
                nominal
            };
        let sample_end = unsafe { pts.add(duration) };
        samples.push((pts_seconds, unsafe { sample_end.seconds() }, sample_end));
    }
    if unsafe { reader.status() } == AVAssetReaderStatus::Failed || samples.is_empty() {
        return None;
    }
    // Compressed samples arrive in decode order; order them by presentation.
    samples.sort_by(|a, b| a.0.total_cmp(&b.0));
    let gap_limit = (4.0 / source_fps).max(1.0);
    let mut end = samples[0].2;
    let mut end_seconds = samples[0].1;
    let mut frames = 1usize;
    let mut last_pts = samples[0].0;
    for &(pts_seconds, sample_end_seconds, sample_end) in &samples[1..] {
        if pts_seconds - end_seconds > gap_limit {
            break;
        }
        frames += 1;
        last_pts = pts_seconds;
        if sample_end_seconds > end_seconds {
            end_seconds = sample_end_seconds;
            end = sample_end;
        }
    }
    let fps = if frames >= 2 && last_pts > samples[0].0 {
        (frames - 1) as f64 / (last_pts - samples[0].0)
    } else {
        source_fps
    };
    let selected = edit
        .map(|input| {
            let base = unsafe { start.seconds() };
            let micros = |t: f64| (t * 1_000_000.).round() / 1_000_000.;
            let from = base + micros(input.start.unwrap_or(0.));
            let through = input.end.map_or(f64::INFINITY, |t| base + micros(t));
            samples[..frames]
                .iter()
                .filter(|(pts, until, _)| *until > from + 1e-9 && *pts < through - 1e-9)
                .count()
        })
        .filter(|&count| count > 0);
    Some(SampleScan {
        selected,
        span: unsafe { end.subtract(start) },
        frames,
        fps,
    })
}

pub(super) fn open_input(input: &Path) -> Result<VideoInput> {
    inspect(input)?.open_input()
}

/// Like `open_input`, with an explicit decoder surface instead of the source-aware choice.
#[cfg(test)]
pub(super) fn open_input_as(input: &Path, pixel_format: u32) -> Result<VideoInput> {
    inspect(input)?.open_input_as(pixel_format)
}

fn decoded_input(inspected: &InspectedSource, pixel_format: u32) -> Result<VideoInput> {
    let InspectedSource {
        info, asset, track, ..
    } = inspected;
    let reader = unsafe { AVAssetReader::assetReaderWithAsset_error(asset) }
        .map_err(|e| anyhow!("AVAssetReader init failed: {e:?}"))?;
    let settings = pixel_format_settings(pixel_format);
    let reader_output = unsafe {
        AVAssetReaderTrackOutput::assetReaderTrackOutputWithTrack_outputSettings(
            track,
            Some(&settings),
        )
    };
    // The importer never mutates the returned sample/pixel data in place.
    unsafe { reader_output.setAlwaysCopiesSampleData(copy_sample_data()) };
    unsafe { reader.addOutput(&reader_output) };

    Ok(VideoInput {
        reader,
        track_output: reader_output,
        info: info.clone(),
    })
}

// Preserve the declared source precision and gamut before any encoder input.
fn pixel_format_settings(pixel_format: u32) -> Retained<NSDictionary<NSString, AnyObject>> {
    let key_cf: &'static CFString = unsafe { kCVPixelBufferPixelFormatTypeKey };
    let key_ns: &NSString = unsafe { &*(key_cf as *const CFString as *const NSString) };

    let val = NSNumber::new_u32(pixel_format);
    let val_obj: &AnyObject = AsRef::<AnyObject>::as_ref(&*val);
    let wide = NSNumber::new_bool(true);
    let wide_obj: &AnyObject = AsRef::<AnyObject>::as_ref(&*wide);
    NSDictionary::<NSString, AnyObject>::from_slices(
        &[
            key_ns,
            unsafe { AVVideoAllowWideColorKey }
                .expect("AVVideoAllowWideColorKey available on supported macOS"),
        ],
        &[val_obj, wide_obj],
    )
}

#[cfg(test)]
mod inspection_tests {
    use super::*;
    use std::{fs, os::unix::fs::symlink};

    #[test]
    fn inspected_source_reuses_scan_and_rejects_replaced_source() {
        let temp = tempfile::tempdir().unwrap();
        let path = temp.path().join("source.mp4");
        let bytes = include_bytes!("../../tests/fixtures/media/vfr-tail-6s.mp4");
        fs::write(&path, bytes).unwrap();
        let before = INSPECTION_COUNT.get();
        let source = inspect(&path).unwrap();
        assert!((source.info.duration_seconds - 6.0).abs() < 0.001);
        let _first = source.open_input().unwrap();
        let _second = source
            .open_input_as(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
            .unwrap();
        assert_eq!(INSPECTION_COUNT.get() - before, 1);
        source.verify().unwrap();
        let replacement = temp.path().join("replacement.mp4");
        fs::write(&replacement, bytes).unwrap();
        fs::rename(replacement, &path).unwrap();
        assert!(source.open_input().is_err());
        assert!(source.verify().is_err());
    }

    #[test]
    fn inspected_source_rejects_symlink_retarget_and_in_place_changes() {
        let temp = tempfile::tempdir().unwrap();
        let first = temp.path().join("first.mp4");
        let second = temp.path().join("second.mp4");
        let link = temp.path().join("source.mp4");
        let bytes = include_bytes!("../../tests/fixtures/media/vfr-tail-6s.mp4");
        fs::write(&first, bytes).unwrap();
        fs::write(&second, bytes).unwrap();
        symlink(&first, &link).unwrap();
        let source = inspect(&link).unwrap();
        fs::remove_file(&link).unwrap();
        symlink(&second, &link).unwrap();
        assert!(source.verify().is_err());
        let source = inspect(&first).unwrap();
        fs::OpenOptions::new()
            .write(true)
            .open(first)
            .unwrap()
            .set_len(1)
            .unwrap();
        assert!(source.verify().is_err());
    }
}
