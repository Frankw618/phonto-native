//! IOSurface-backed frames shared by interpolation and spatial enhancement.
use anyhow::{Context, Result, ensure};
use objc2::{AnyThread, rc::Retained, runtime::AnyObject};
use objc2_core_foundation::{CFDictionary, CFRetained};
use objc2_core_media::CMTime;
use objc2_core_video::{CVPixelBuffer, CVPixelBufferPool, kCVPixelFormatType_64RGBAHalf};
use objc2_foundation::{NSDictionary, NSNumber, NSString};
use objc2_video_toolbox::VTFrameProcessorFrame;
use std::ptr::{self, NonNull};

pub(super) struct ImagePool(CFRetained<CVPixelBufferPool>, std::cell::Cell<usize>);

impl ImagePool {
    pub fn new(attributes: &NSDictionary<NSString, AnyObject>) -> Result<Self> {
        // NSDictionary and CFDictionary are toll-free bridged.
        let cf = unsafe { &*(attributes as *const _ as *const CFDictionary) };
        let mut raw = ptr::null_mut();
        let status =
            unsafe { CVPixelBufferPool::create(None, None, Some(cf), NonNull::from(&mut raw)) };
        ensure!(status == 0, "Frame pool creation failed: CVReturn {status}");
        Ok(Self(
            unsafe { CFRetained::from_raw(NonNull::new(raw).context("No frame pool")?) },
            std::cell::Cell::new(super::memory_pressure::generation()),
        ))
    }

    pub fn half(width: i32, height: i32) -> Result<Self> {
        Self::raster(width, height, kCVPixelFormatType_64RGBAHalf)
    }

    pub fn raster(width: i32, height: i32, format: u32) -> Result<Self> {
        use objc2_core_video::{
            kCVPixelBufferHeightKey, kCVPixelBufferIOSurfacePropertiesKey,
            kCVPixelBufferPixelFormatTypeKey, kCVPixelBufferWidthKey,
        };
        let keys = unsafe {
            [
                kCVPixelBufferWidthKey,
                kCVPixelBufferHeightKey,
                kCVPixelBufferPixelFormatTypeKey,
                kCVPixelBufferIOSurfacePropertiesKey,
            ]
            .map(|key| &*(key as *const _ as *const NSString))
        };
        let w = NSNumber::new_i32(width);
        let h = NSNumber::new_i32(height);
        let pixel_format = NSNumber::new_u32(format);
        let surface = NSDictionary::<NSString, AnyObject>::new();
        let values: [&AnyObject; 4] = [
            (*w).as_ref(),
            (*h).as_ref(),
            (*pixel_format).as_ref(),
            (*surface).as_ref(),
        ];
        Self::new(&NSDictionary::from_slices(&keys, &values))
    }

    pub fn buffer(&self) -> Result<CFRetained<CVPixelBuffer>> {
        let generation = super::memory_pressure::generation();
        if self.1.replace(generation) != generation {
            self.0
                .flush(objc2_core_video::CVPixelBufferPoolFlushFlags::ExcessBuffers);
        }
        let mut raw = ptr::null_mut();
        let status = unsafe {
            CVPixelBufferPool::create_pixel_buffer(None, &self.0, NonNull::from(&mut raw))
        };
        ensure!(status == 0, "Frame allocation failed: CVReturn {status}");
        Ok(unsafe { CFRetained::from_raw(NonNull::new(raw).context("No pixel buffer")?) })
    }
}

pub(super) fn frame(
    buffer: &CVPixelBuffer,
    time: CMTime,
) -> Result<Retained<VTFrameProcessorFrame>> {
    unsafe {
        VTFrameProcessorFrame::initWithBuffer_presentationTimeStamp(
            VTFrameProcessorFrame::alloc(),
            buffer,
            time,
        )
    }
    .context("VideoToolbox rejected an input or destination frame")
}
