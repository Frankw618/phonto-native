//! Process large sources as overlapping native video tiles without shrinking
//! the input. All coordinates are in encoded (unrotated) pixel space.
use super::{frame_processor::ImagePool, frames::half_to_f32};
use anyhow::{Result, ensure};
use objc2_core_foundation::CFRetained;
use objc2_core_video::{
    CVPixelBuffer, CVPixelBufferGetBaseAddress, CVPixelBufferGetBytesPerRow,
    CVPixelBufferGetHeight, CVPixelBufferGetPixelFormatType, CVPixelBufferGetWidth,
    CVPixelBufferLockBaseAddress, CVPixelBufferLockFlags, CVPixelBufferUnlockBaseAddress,
    kCVPixelFormatType_64RGBAHalf,
};
use std::ptr::NonNull;

const CONTEXT: usize = 64;
// A 40-pixel transition fits well inside the 128-pixel overlap. Its
// smoothstep derivative reaches zero at either edge of the blend.
const FEATHER: usize = 20;

#[derive(Clone, Copy, Debug)]
struct Axis {
    extent: usize,
    step: usize,
    count: usize,
    tile: usize,
}

impl Axis {
    fn new(extent: usize, limit: usize) -> Self {
        if extent <= limit {
            return Self {
                extent,
                step: extent,
                count: 1,
                tile: extent,
            };
        }
        let count = extent.div_ceil(limit - CONTEXT * 2);
        // Four-pixel alignment keeps all 1.5x sample centers on the same grid.
        let step = extent.div_ceil(count).next_multiple_of(4);
        Self {
            extent,
            count,
            step,
            tile: step + 2 * CONTEXT,
        }
    }
    fn section(self, index: usize, scale: f64) -> Section {
        let left = index * self.step;
        let right = ((index + 1) * self.step).min(self.extent);
        let offset = left.saturating_sub(CONTEXT).min(self.extent - self.tile);
        let scaled = |v: usize| (v as f64 * scale) as usize;
        let fade = scaled(FEATHER * 2);
        Section {
            offset,
            source_origin: scaled(offset),
            start: scaled(left.saturating_sub(FEATHER)),
            end: scaled((right + FEATHER).min(self.extent)),
            incoming: if index == 0 { 0 } else { fade },
            outgoing: if index + 1 == self.count { 0 } else { fade },
        }
    }
}
#[derive(Clone, Copy, Debug)]
struct Section {
    offset: usize,
    source_origin: usize,
    start: usize,
    end: usize,
    incoming: usize,
    outgoing: usize,
}
impl Section {
    fn weight(self, x: usize) -> f32 {
        let t = if x < self.start + self.incoming {
            (x - self.start + 1) as f32 / (self.incoming + 1) as f32
        } else if x >= self.end - self.outgoing {
            (self.end - x) as f32 / (self.outgoing + 1) as f32
        } else {
            return 1.0;
        };
        t * t * (3.0 - 2.0 * t)
    }
}

#[derive(Clone, Copy)]
pub(super) struct Layout {
    x: Axis,
    y: Axis,
}
impl Layout {
    pub fn new(width: i32, height: i32) -> Self {
        Self {
            x: Axis::new(width as usize, 1920),
            y: Axis::new(height as usize, 1080),
        }
    }
    pub fn dimensions(self) -> (i32, i32) {
        (self.x.tile as i32, self.y.tile as i32)
    }
    pub fn count(self) -> usize {
        self.x.count * self.y.count
    }
}

pub(super) struct Mosaic {
    layout: Layout,
    scale: f64,
    input: ImagePool,
    assembled: ImagePool,
}

impl Mosaic {
    pub fn new(layout: Layout, scale: f64) -> Result<Self> {
        let (w, h) = layout.dimensions();
        let assembled = ImagePool::half(
            (layout.x.extent as f64 * scale) as i32,
            (layout.y.extent as f64 * scale) as i32,
        )?;
        Ok(Self {
            layout,
            scale,
            input: ImagePool::half(w, h)?,
            assembled,
        })
    }
    pub fn render(
        &self,
        source: &CVPixelBuffer,
        mut process: impl FnMut(usize, &CVPixelBuffer) -> Result<CFRetained<CVPixelBuffer>>,
    ) -> Result<CFRetained<CVPixelBuffer>> {
        let final_image = self.assembled.buffer()?;
        let layout = self.layout;
        // Only CPU copy/blending occurs on these two locked surfaces. Model
        // input/output surfaces are unlocked before every native submission.
        let original = source;
        let source = Pixels::lock(source, false)?;
        let mut output = Pixels::lock(&final_image, true)?;
        ensure!(
            source.width == layout.x.extent && source.height == layout.y.extent,
            "Source dimensions changed"
        );
        for row in 0..layout.y.count {
            let y = layout.y.section(row, self.scale);
            for col in 0..layout.x.count {
                super::analysis_control::checkpoint()?;
                let x = layout.x.section(col, self.scale);
                let cropped = self.input.buffer()?;
                {
                    let mut tile = Pixels::lock(&cropped, true)?;
                    ensure!(
                        x.offset + tile.width <= source.width
                            && y.offset + tile.height <= source.height,
                        "Tile outside input"
                    );
                    for dy in 0..tile.height {
                        tile.copy(0, dy, &source, x.offset, y.offset + dy, tile.width);
                    }
                }
                super::upscale::propagate_color(original, &cropped);
                let rendered = process(row * layout.x.count + col, &cropped)?;
                let patch = Pixels::lock(&rendered, false)?;
                output.overlay(&patch, x, y)?;
            }
        }
        drop(output);
        Ok(final_image)
    }
}

/// A single locked RGBA16F surface. All accesses use visible pixel lengths,
/// never the uninitialized alignment padding between rows.
struct Pixels<'a> {
    buffer: &'a CVPixelBuffer,
    flags: CVPixelBufferLockFlags,
    ptr: NonNull<u16>,
    width: usize,
    height: usize,
    stride: usize,
}
impl<'a> Pixels<'a> {
    fn lock(buffer: &'a CVPixelBuffer, write: bool) -> Result<Self> {
        let flags = if write {
            CVPixelBufferLockFlags::empty()
        } else {
            CVPixelBufferLockFlags::ReadOnly
        };
        let width = CVPixelBufferGetWidth(buffer);
        let height = CVPixelBufferGetHeight(buffer);
        let bytes = CVPixelBufferGetBytesPerRow(buffer);
        ensure!(
            CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_64RGBAHalf
                && bytes >= width * 8
                && bytes.is_multiple_of(2),
            "Expected RGBA half float rows"
        );
        ensure!(
            unsafe { CVPixelBufferLockBaseAddress(buffer, flags) } == 0,
            "Cannot access tile surface"
        );
        let Some(ptr) = NonNull::new(CVPixelBufferGetBaseAddress(buffer).cast::<u16>()) else {
            unsafe { CVPixelBufferUnlockBaseAddress(buffer, flags) };
            anyhow::bail!("Tile surface has no address")
        };
        Ok(Self {
            buffer,
            flags,
            ptr,
            width,
            height,
            stride: bytes / 2,
        })
    }
    fn at(&self, x: usize, y: usize, count: usize) -> *mut u16 {
        assert!(y < self.height && x + count <= self.width);
        // SAFETY: CoreVideo guarantees the locked base address for height
        // rows. The requested span fits the visible four-component pixels.
        unsafe { self.ptr.as_ptr().add(y * self.stride + x * 4) }
    }
    fn copy(&mut self, x: usize, y: usize, from: &Pixels<'_>, sx: usize, sy: usize, count: usize) {
        assert!(self.flags.is_empty());
        // SAFETY: these buffers belong to independent source and output pools.
        unsafe {
            std::ptr::copy_nonoverlapping(from.at(sx, sy, count), self.at(x, y, count), count * 4)
        };
    }
    fn overlay(&mut self, patch: &Pixels<'_>, x: Section, y: Section) -> Result<()> {
        ensure!(
            self.flags.is_empty()
                && x.end <= self.width
                && y.end <= self.height
                && x.start >= x.source_origin
                && y.start >= y.source_origin
                && x.end - x.source_origin <= patch.width
                && y.end - y.source_origin <= patch.height,
            "Processed tile does not cover its target"
        );
        for dy in y.start..y.end {
            let sy = dy - y.source_origin;
            let top = dy < y.start + y.incoming;
            let blend_end = if top { x.end } else { x.start + x.incoming };
            let wy = if top { y.weight(dy) } else { 1.0 };
            for dx in x.start..blend_end {
                let wx = x.weight(dx);
                // Normalize contributions at four-way intersections. The next
                // column supplies the right-hand remainder of this scanline.
                let weight = if dx >= x.end - x.outgoing {
                    wy * wx / (1.0 - wy + wy * wx)
                } else {
                    wy * wx
                };
                let dest = self.at(dx, dy, 1);
                let input = patch.at(dx - x.source_origin, sy, 1);
                // SAFETY: Only previously written overlap pixels are read.
                // Each pointer addresses one complete RGBA16F pixel.
                for component in 0..4 {
                    unsafe {
                        let a = *dest.add(component);
                        let b = *input.add(component);
                        if a == b && a & 0x7c00 != 0x7c00 {
                            continue;
                        }
                        let old = half_to_f32(a);
                        let next = half_to_f32(b);
                        *dest.add(component) = to_half((next - old).mul_add(weight, old));
                    }
                }
            }
            if blend_end < x.end {
                self.copy(
                    blend_end,
                    dy,
                    patch,
                    blend_end - x.source_origin,
                    sy,
                    x.end - blend_end,
                )
            }
        }
        Ok(())
    }
}
impl Drop for Pixels<'_> {
    fn drop(&mut self) {
        unsafe { CVPixelBufferUnlockBaseAddress(self.buffer, self.flags) };
    }
}

// Round finite normal and subnormal colors to binary16 without clamping HDR
// values to SDR. Saturate only outside the representable half-float range.
fn to_half(value: f32) -> u16 {
    if !value.is_finite() {
        return 0;
    }
    let bits = value.to_bits();
    let sign = ((bits >> 16) as u16) & 0x8000;
    let abs = bits & 0x7fff_ffff;
    let magnitude = if abs < 0x3880_0000 {
        (value.abs() * 16_777_216.0).round_ties_even() as u16
    } else if abs > 0x477f_e000 {
        0x7bff
    } else {
        ((abs - 0x3800_0000 + 0xfff + ((abs >> 13) & 1)) >> 13) as u16
    };
    sign | magnitude
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn smooth_overlap_controls_brightness_steps_even_at_high_dynamic_range() {
        let section = Axis::new(3840, 1920).section(1, 1.5);
        let weights: Vec<_> = (0..section.incoming)
            .map(|i| section.weight(section.start + i))
            .collect();
        assert!(weights[0] < 0.001 && *weights.last().unwrap() > 0.999);
        for pair in weights.windows(2) {
            assert!(pair[0] < pair[1]);
            // The previous 24-source-pixel linear blend changes by 1/37.
            assert!(pair[1] - pair[0] < 1.0 / 37.0);
        }
        for (left, right) in weights.iter().zip(weights.iter().rev()) {
            assert!((left + right - 1.0).abs() < 1e-6)
        }
    }

    #[test]
    fn finite_half_colors_round_trip_including_hdr_and_negative_values() {
        for bits in 0..=u16::MAX {
            let value = half_to_f32(bits);
            if value.is_finite() {
                assert_eq!(to_half(value), bits);
            }
        }
    }

    #[test]
    fn overlapping_axes_are_bounded_and_have_unit_weight() {
        for (extent, limit) in [
            (1920, 1920),
            (1922, 1920),
            (3840, 1920),
            (2160, 1080),
            (1440, 1080),
            (4096, 1920),
            (2560, 1920),
            (1080, 1080),
            (1800, 1080),
        ] {
            let axis = Axis::new(extent, limit);
            assert!(axis.tile <= limit);
            for scale in [1.5, 2.0, 3.0, 4.0] {
                let mut total = vec![0.0; (scale * extent as f64) as usize];
                for i in 0..axis.count {
                    let part = axis.section(i, scale);
                    assert!(part.offset + axis.tile <= extent);
                    assert!(
                        part.start >= part.source_origin
                            && part.end - part.source_origin <= (scale * axis.tile as f64) as usize
                    );
                    for (dx, w) in total[part.start..part.end].iter_mut().enumerate() {
                        *w += part.weight(part.start + dx);
                    }
                }
                assert!(total.iter().all(|w| (w - 1.0).abs() < 0.00001));
            }
        }
    }

    #[test]
    fn mosaics_preserve_every_pixel_across_four_way_crossings_and_edge_tiles() {
        let layout = Layout {
            x: Axis::new(420, 340),
            y: Axis::new(404, 340),
        };
        assert_eq!(layout.count(), 4);
        let input = ImagePool::half(420, 404).unwrap().buffer().unwrap();
        let mosaic = Mosaic::new(layout, 1.0).unwrap();
        for shift in [0, 7, 13] {
            {
                let pixels = Pixels::lock(&input, true).unwrap();
                for y in 0..pixels.height {
                    for x in 0..pixels.width {
                        let value = to_half(((x * 3 + y * 7 + shift) % 127) as f32 / 32.0 - 0.25);
                        for c in 0..4 {
                            unsafe { *pixels.at(x, y, 1).add(c) = value }
                        }
                    }
                }
            }
            let assembled = mosaic
                .render(&input, |_, tile| Ok(CFRetained::from(tile)))
                .unwrap();
            let before = Pixels::lock(&input, false).unwrap();
            let after = Pixels::lock(&assembled, false).unwrap();
            for y in 0..before.height {
                let row = |p: &Pixels<'_>| unsafe {
                    std::slice::from_raw_parts(p.at(0, y, p.width), p.width * 4)
                };
                assert_eq!(row(&before), row(&after));
            }
        }
    }
}
