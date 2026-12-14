//! Conservative, read-only container checks. These do not replace testing the
//! actual Apple renderer across lock/unlock cycles.
use anyhow::{Context, Result, bail, ensure};
use objc2_av_foundation::AVAssetReaderStatus;
use objc2_core_foundation::{CFData, CFDictionary, CFRetained, CFString, CFType};
use objc2_core_media::{
    CMBlockBuffer, CMFormatDescription, CMSampleBuffer,
    kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms,
};
use std::{
    fs::File,
    io::{Read, Seek, SeekFrom},
    path::Path,
    ptr::NonNull,
};

fn validation(message: impl Into<String>, detail: super::protocol::UserDetail) -> anyhow::Error {
    super::protocol::failure_detailed(
        crate::macos_live_lockscreen::protocol::ErrorCode::ValidationFailed,
        message,
        detail,
    )
}

pub(super) fn verify_png(path: &Path) -> Result<()> {
    check_png(path).map_err(|error| {
        validation(
            format!("{error:#}"),
            super::protocol::UserDetail::new("backend.detail.invalid_thumbnail", "The generated thumbnail is not a valid PNG image, so the video was not registered. Try again; if it still fails, try another video or selection."),
        )
    })
}

fn check_png(path: &Path) -> Result<()> {
    let mut f = File::open(path).context("opening thumbnail")?;
    ensure!(
        f.metadata()?.len() <= 16 * 1024 * 1024,
        "thumbnail is unexpectedly large"
    );
    let mut bytes = Vec::new();
    f.read_to_end(&mut bytes)?;
    ensure!(
        bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
        "thumbnail is not PNG"
    );
    let mut pos = 8;
    let mut header = false;
    let mut data = false;
    loop {
        ensure!(
            bytes.len().saturating_sub(pos) >= 12,
            "PNG is truncated before IEND"
        );
        let size = u32::from_be_bytes(bytes[pos..pos + 4].try_into()?) as usize;
        ensure!(size <= bytes.len() - pos - 12, "truncated PNG chunk");
        let kind = &bytes[pos + 4..pos + 8];
        let payload = &bytes[pos + 8..pos + 8 + size];
        let expected = u32::from_be_bytes(bytes[pos + 8 + size..pos + 12 + size].try_into()?);
        let mut crc = !0u32;
        for byte in &bytes[pos + 4..pos + 8 + size] {
            crc ^= *byte as u32;
            for _ in 0..8 {
                crc = (crc >> 1) ^ (0xEDB88320u32 & 0u32.wrapping_sub(crc & 1));
            }
        }
        ensure!(!crc == expected, "PNG chunk checksum mismatch");
        if !header {
            ensure!(
                kind == b"IHDR" && size == 13,
                "PNG must begin with a complete IHDR"
            );
            ensure!(
                u32::from_be_bytes(payload[..4].try_into()?) > 0
                    && u32::from_be_bytes(payload[4..8].try_into()?) > 0,
                "empty PNG dimensions"
            );
            header = true;
        } else if kind == b"IHDR" {
            bail!("duplicate PNG header");
        }
        if kind == b"IDAT" && size > 0 {
            data = true;
        }
        pos += size + 12;
        if kind == b"IEND" {
            ensure!(
                size == 0 && data && pos == bytes.len(),
                "invalid PNG end or missing image data"
            );
            return Ok(());
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
struct HevcConfig {
    profile_idc: u8,
    declared_layers: u8,
    vps_layers: Vec<u8>,
    nal_length_size: usize,
}
#[derive(Default)]
struct MovieScan {
    dimensions: Vec<(i32, i32)>,
    frame_counts: Vec<usize>,
    configs: Vec<HevcConfig>,
    media_ranges: Vec<(u64, u64)>,
}

/// What an HEVC video declares and actually carries, for diagnostics.
#[derive(Clone, Debug, serde::Serialize, serde::Deserialize)]
pub struct LayerReport {
    pub declared_layers: u8,
    pub vps_layers: Vec<u8>,
    pub vcl_counts: [u64; 7],
}

/// The retained immutable description makes pointer reuse impossible. A new
/// description is parsed and compared, while every sample's NALs are inspected.
#[derive(Default)]
pub(super) struct LayerInspector {
    description: Option<CFRetained<CMFormatDescription>>,
    config: Option<HevcConfig>,
    counts: [u64; 7],
    #[cfg(test)]
    pub description_parses: usize,
}

impl LayerInspector {
    /// `false` identifies a non-HEVC track; malformed HEVC remains an error.
    pub fn observe(&mut self, sample: &CMSampleBuffer) -> Result<bool> {
        if unsafe { sample.num_samples() } == 0 {
            return Ok(true);
        }
        let description = unsafe { sample.format_description() }
            .context("compressed video sample has no format description")?;
        if ![u32::from_be_bytes(*b"hvc1"), u32::from_be_bytes(*b"hev1")]
            .contains(&unsafe { description.media_sub_type() })
        {
            ensure!(
                self.config.is_none(),
                "video codec changes within the selected track"
            );
            return Ok(false);
        }
        if !self
            .description
            .as_ref()
            .is_some_and(|previous| std::ptr::eq::<CMFormatDescription>(&**previous, &*description))
        {
            let config = sample_hevc_config(&description)?;
            if let Some(previous) = &self.config {
                ensure!(
                    previous == &config,
                    "HEVC configuration changes within the selected video track"
                );
            }
            self.config = Some(config);
            self.description = Some(description);
            #[cfg(test)]
            {
                self.description_parses += 1;
            }
        }
        let block = unsafe { sample.data_buffer() }
            .context("compressed HEVC video sample has no data buffer")?;
        inspect_sample_vcl_layers(
            &block,
            self.config
                .as_ref()
                .expect("description was inspected")
                .nal_length_size,
            &mut self.counts,
        )?;
        Ok(true)
    }

    pub fn finish(self) -> Result<LayerReport> {
        let config = self
            .config
            .context("selected video track contains no readable samples")?;
        Ok(LayerReport {
            declared_layers: config.declared_layers,
            vps_layers: config.vps_layers,
            vcl_counts: self.counts,
        })
    }
}

/// Temporal-layer statistics for the same first video track used by source
/// probing/decoding. Ordinary Main/Main10 and single-layer videos are valid
/// diagnostics; only a positively identified non-HEVC track returns `None`.
pub(super) fn layer_report(path: &Path) -> Result<Option<LayerReport>> {
    let input = super::source::open_compressed_input(path)?;
    ensure!(
        unsafe { input.reader.startReading() },
        "cannot start compressed video reader: {:?}",
        unsafe { input.reader.error() }
    );
    let mut inspector = LayerInspector::default();
    while let Some(sample) = unsafe { input.output.copyNextSampleBuffer() } {
        if !inspector.observe(&sample)? {
            return Ok(None);
        }
    }
    ensure!(
        unsafe { input.reader.status() } == AVAssetReaderStatus::Completed,
        "compressed video reader did not finish: {:?}",
        unsafe { input.reader.error() }
    );
    Ok(Some(inspector.finish()?))
}

fn sample_hevc_config(description: &CMFormatDescription) -> Result<HevcConfig> {
    let extensions = unsafe { description.extensions() }
        .context("HEVC video format has no extension dictionary")?;
    // Core Media guarantees CFString keys and property-list values here.
    let extensions = unsafe { extensions.cast_unchecked::<CFString, CFType>() };
    let atoms = extensions
        .get(unsafe { kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms })
        .context("HEVC video format has no sample-description atoms")?;
    let atoms = atoms
        .downcast_ref::<CFDictionary>()
        .context("HEVC sample-description atoms are not a dictionary")?;
    // SampleDescriptionExtensionAtoms has the same documented key/value types.
    let atoms = unsafe { atoms.cast_unchecked::<CFString, CFType>() };
    let hvcc = atoms
        .get(CFString::from_str("hvcC").as_ref())
        .context("HEVC video format has no hvcC configuration")?;
    let hvcc = hvcc
        .downcast_ref::<CFData>()
        .context("HEVC hvcC configuration is not data")?;
    // The sample owns an immutable format description for this entire read.
    parse_hvcc(unsafe { hvcc.as_bytes_unchecked() })
}

fn inspect_sample_vcl_layers(
    block: &CMBlockBuffer,
    length_size: usize,
    counts: &mut [u64; 7],
) -> Result<()> {
    ensure!(
        matches!(length_size, 1 | 2 | 4),
        "unsupported HEVC NAL length field"
    );
    let end = unsafe { block.data_length() };
    ensure!(end > 0, "empty compressed HEVC video sample");
    let mut pos = 0;
    while pos < end {
        ensure!(end - pos >= length_size, "truncated sample NAL length");
        let mut length = [0u8; 4];
        copy_sample_bytes(block, pos, &mut length[4 - length_size..])?;
        pos += length_size;
        let size = u32::from_be_bytes(length) as usize;
        ensure!(
            size >= 2 && size <= end - pos,
            "invalid video sample NAL payload length"
        );
        let mut header = [0; 2];
        copy_sample_bytes(block, pos, &mut header)?;
        count_vcl_header(header, counts)?;
        pos += size;
    }
    Ok(())
}

fn copy_sample_bytes(block: &CMBlockBuffer, offset: usize, destination: &mut [u8]) -> Result<()> {
    // Copying these tiny headers also handles non-contiguous CMBlockBuffers;
    // no full-sample allocation or retained sample collection is needed.
    let status = unsafe {
        block.copy_data_bytes(
            offset,
            destination.len(),
            NonNull::new(destination.as_mut_ptr().cast()).expect("slice pointer is non-null"),
        )
    };
    ensure!(
        status == 0,
        "cannot read compressed HEVC sample bytes: {status}"
    );
    Ok(())
}

pub(super) fn verify_mov(path: &Path) -> Result<()> {
    verify_mov_report(path).map(|_| ())
}

/// Return the statistics from the same complete on-disk compatibility check.
pub(super) fn verify_mov_report(path: &Path) -> Result<LayerReport> {
    verify_output(path, None)
}

/// A newly encoded MOV must contain the promised dimensions and sample count.
/// Historic verification remains independent of the source and its recipe.
pub(super) fn verify_output(
    path: &Path,
    expected: Option<&super::transcode::TranscodeReport>,
) -> Result<LayerReport> {
    let mut f = File::open(path).context("opening installed video")?;
    let len = f.metadata()?.len();
    let mut scan = MovieScan::default();
    scan_boxes(&mut f, 0, len, 0, &mut scan, false)?;
    ensure!(
        scan.configs.len() == 1,
        "expected one HEVC sample configuration in the generated video"
    );
    ensure!(
        !scan.media_ranges.is_empty(),
        "video has no nonempty media-data box"
    );
    if let Some(report) = expected {
        ensure!(
            scan.dimensions == [(report.output.width, report.output.height)],
            "MOV dimensions differ from the requested output"
        );
        ensure!(
            scan.frame_counts == [report.frames],
            "MOV sample count differs from the encoded stream"
        );
    }
    let config = &scan.configs[0];
    verify_wallpaper_config(config)?;
    let counts = inspect_vcl_layers(&mut f, &scan.media_ranges, config.nal_length_size)?;
    log::debug!(
        "HEVC Main10: hvcC numTemporalLayers={}, VPS temporal layers={:?}, VCL layer counts={counts:?}",
        config.declared_layers,
        config.vps_layers
    );
    if !(counts[0] > 0 && counts[1..].iter().any(|&n| n > 0)) {
        return Err(super::protocol::failure_detailed(
            crate::macos_live_lockscreen::protocol::ErrorCode::ValidationFailed,
            format!(
                "encoded video does not contain both a base and enhancement temporal layer: hvcC={}, VPS={:?}, VCL counts={counts:?}",
                config.declared_layers, config.vps_layers
            ),
            super::protocol::UserDetail::new(
                "backend.detail.missing_encoded_temporal_layers",
                "The encoded video has only a base temporal layer, with no enhancement layer. Apple’s lock screen player requires both. Offline and real-time encoding both produced this result. Try another selection or video.",
            ),
        ));
    }
    Ok(LayerReport {
        declared_layers: config.declared_layers,
        vps_layers: config.vps_layers.clone(),
        vcl_counts: counts,
    })
}

fn scan_boxes(
    f: &mut File,
    start: u64,
    end: u64,
    depth: usize,
    scan: &mut MovieScan,
    sample_extensions: bool,
) -> Result<()> {
    ensure!(depth <= 16, "video container nesting is excessive");
    let mut pos = start;
    while pos < end {
        // QuickTime ImageDescription extension lists can end with a 32-bit
        // zero terminator. Accept it only here, never as generic box padding.
        if sample_extensions && end - pos == 4 {
            f.seek(SeekFrom::Start(pos))?;
            let mut terminator = [0; 4];
            f.read_exact(&mut terminator)?;
            ensure!(
                terminator == [0; 4],
                "invalid sample-description terminator"
            );
            break;
        }
        ensure!(end - pos >= 8, "truncated video box header");
        f.seek(SeekFrom::Start(pos))?;
        let mut header = [0; 8];
        f.read_exact(&mut header)?;
        let short = u32::from_be_bytes(header[..4].try_into()?) as u64;
        let (size, header_len) = if short == 1 {
            let mut wide = [0; 8];
            f.read_exact(&mut wide)?;
            (u64::from_be_bytes(wide), 16)
        } else if short == 0 {
            (end - pos, 8)
        } else {
            (short, 8)
        };
        ensure!(
            size >= header_len && size <= end - pos,
            "invalid video box size"
        );
        let payload = pos + header_len;
        let limit = pos + size;
        match &header[4..8] {
            b"moov" | b"trak" | b"mdia" | b"minf" | b"stbl" => {
                scan_boxes(f, payload, limit, depth + 1, scan, false)?
            }
            b"stsd" => {
                ensure!(limit - payload >= 8, "truncated sample-description box");
                scan_boxes(f, payload + 8, limit, depth + 1, scan, false)?;
            }
            b"hvc1" | b"hev1" => {
                ensure!(limit - payload >= 78, "truncated visual sample entry");
                f.seek(SeekFrom::Start(payload + 24))?;
                let mut dims = [0; 4];
                f.read_exact(&mut dims)?;
                scan.dimensions.push((
                    i32::from(u16::from_be_bytes([dims[0], dims[1]])),
                    i32::from(u16::from_be_bytes([dims[2], dims[3]])),
                ));
                scan_boxes(f, payload + 78, limit, depth + 1, scan, true)?;
            }
            b"stsz" | b"stz2" => {
                ensure!(limit - payload >= 12, "truncated sample size table");
                f.seek(SeekFrom::Start(payload + 8))?;
                let mut count = [0; 4];
                f.read_exact(&mut count)?;
                scan.frame_counts.push(u32::from_be_bytes(count) as usize);
            }
            b"hvcC" => {
                ensure!(
                    limit - payload <= 1024 * 1024,
                    "HEVC configuration is excessive"
                );
                let mut data = vec![0; (limit - payload) as usize];
                f.read_exact(&mut data)?;
                scan.configs.push(parse_hvcc(&data)?);
            }
            b"mdat" if limit > payload => scan.media_ranges.push((payload, limit)),
            _ => {}
        }
        pos = limit;
    }
    Ok(())
}

// Phonto generates a single video-only track. Its mdat payload is therefore a
// sequence of length-prefixed HEVC NAL units, without audio or other-track data.
fn inspect_vcl_layers(f: &mut File, ranges: &[(u64, u64)], length_size: usize) -> Result<[u64; 7]> {
    ensure!(
        matches!(length_size, 1 | 2 | 4),
        "unsupported HEVC NAL length field"
    );
    let mut counts = [0; 7];
    for &(start, end) in ranges {
        let mut pos = start;
        while pos < end {
            ensure!(
                end - pos >= length_size as u64,
                "truncated media NAL length"
            );
            f.seek(SeekFrom::Start(pos))?;
            let mut length = [0u8; 4];
            f.read_exact(&mut length[4 - length_size..])?;
            let size = u32::from_be_bytes(length) as u64;
            pos += length_size as u64;
            ensure!(
                size >= 2 && size <= end - pos,
                "invalid video-only NAL payload length"
            );
            let mut header = [0; 2];
            f.read_exact(&mut header)?;
            count_vcl_header(header, &mut counts)?;
            pos += size;
        }
    }
    Ok(counts)
}

fn count_vcl_header(header: [u8; 2], counts: &mut [u64; 7]) -> Result<()> {
    let temporal_plus_one = header[1] & 7;
    ensure!(
        header[0] & 0x80 == 0 && temporal_plus_one > 0,
        "invalid HEVC NAL header"
    );
    if (header[0] >> 1) & 63 <= 31 {
        counts[(temporal_plus_one - 1) as usize] += 1;
    }
    Ok(())
}

fn parse_hvcc(data: &[u8]) -> Result<HevcConfig> {
    ensure!(data.len() <= 1024 * 1024, "HEVC configuration is excessive");
    ensure!(
        data.len() >= 23 && data[0] == 1,
        "invalid HEVC configuration"
    );
    let layers = (data[21] >> 3) & 7;
    let mut pos = 23;
    let mut vps_layers = Vec::new();
    for _ in 0..data[22] {
        ensure!(data.len().saturating_sub(pos) >= 3, "truncated HEVC array");
        let typ = data[pos] & 63;
        let count = u16::from_be_bytes(data[pos + 1..pos + 3].try_into()?) as usize;
        pos += 3;
        for _ in 0..count {
            ensure!(
                data.len().saturating_sub(pos) >= 2,
                "truncated HEVC NAL length"
            );
            let len = u16::from_be_bytes(data[pos..pos + 2].try_into()?) as usize;
            pos += 2;
            ensure!(len <= data.len().saturating_sub(pos), "truncated HEVC NAL");
            if typ == 32 {
                ensure!(len >= 4 && (data[pos] >> 1) & 63 == 32, "invalid HEVC VPS");
                // The max_sub_layers_minus1 bits precede the first possible
                // emulation-prevention sequence in the VPS payload.
                vps_layers.push(((data[pos + 3] >> 1) & 7) + 1);
            }
            pos += len;
        }
    }
    Ok(HevcConfig {
        profile_idc: data[1] & 31,
        declared_layers: layers,
        vps_layers,
        nal_length_size: usize::from((data[21] & 3) + 1),
    })
}

fn verify_wallpaper_config(config: &HevcConfig) -> Result<()> {
    if config.profile_idc != 2 {
        return Err(validation(
            "video profile is not HEVC Main10",
            super::protocol::UserDetail::new(
                "backend.detail.invalid_hevc_profile",
                "The encoded video does not use the HEVC Main10 profile required by the system wallpaper player.",
            ),
        ));
    }
    ensure!(
        !config.vps_layers.is_empty(),
        "HEVC configuration contains no VPS"
    );
    // ISO/IEC 14496-15 defines 0 as unknown. Apple's writer has also been
    // observed declaring 1 even when both VPS and actual VCL NALs have two
    // layers. Keep the container declaration for diagnostics; trust neither it
    // nor the VPS alone. verify_mov checks the actual generated VCL headers.
    // See https://ffmpeg.org/doxygen/trunk/hevc_8c_source.html (hvcc_parse_vps).
    if !config.vps_layers.iter().all(|&count| count >= 2) {
        return Err(validation(
            format!(
                "HEVC VPS must declare at least two temporal layers; hvcC={}, VPS={:?}",
                config.declared_layers, config.vps_layers
            ),
            super::protocol::UserDetail::new(
                "backend.detail.missing_declared_temporal_layers",
                "The encoded video’s parameter sets do not declare the two temporal layers required by Apple’s lock screen player. Irregular frame timing or a low source frame rate can cause this.",
            ),
        ));
    }
    Ok(())
}
