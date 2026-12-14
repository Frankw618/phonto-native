//! Memory pressure only changes buffering. Never alter the output plan,
//! interpolation phases, model, precision, bitrate or temporal references.
use std::{
    ffi::c_void,
    ptr::{self, NonNull},
    sync::atomic::{AtomicUsize, Ordering},
};

const NORMAL: usize = 1;
const WARNING: usize = 2;
const CRITICAL: usize = 4;
static LEVEL: AtomicUsize = AtomicUsize::new(NORMAL);
static TRIM: AtomicUsize = AtomicUsize::new(0);

// Public libdispatch C interfaces in dispatch/source.h and dispatch/object.h.
// The callback uses only its owning source and process-lifetime atomics.
unsafe extern "C" {
    static _dispatch_source_type_memorypressure: u8;
    fn dispatch_source_create(
        kind: *const c_void,
        handle: usize,
        mask: usize,
        queue: *mut c_void,
    ) -> *mut c_void;
    fn dispatch_set_context(source: *mut c_void, context: *mut c_void);
    fn dispatch_source_set_event_handler_f(
        source: *mut c_void,
        handler: extern "C" fn(*mut c_void),
    );
    fn dispatch_source_get_data(source: *mut c_void) -> usize;
    fn dispatch_resume(source: *mut c_void);
    fn dispatch_source_cancel(source: *mut c_void);
    fn dispatch_release(source: *mut c_void);
}

extern "C" fn pressure_changed(source: *mut c_void) {
    let level = unsafe { dispatch_source_get_data(source) };
    LEVEL.store(level, Ordering::Relaxed);
    if level & (WARNING | CRITICAL) != 0 {
        TRIM.fetch_add(1, Ordering::Relaxed);
    }
}

pub(super) struct Monitor(NonNull<c_void>);

impl Monitor {
    pub(super) fn start() -> Option<Self> {
        // The source stays alive through delivery. No pointer into the stack,
        // writer, or a pixel pool crosses into the dispatch callback.
        let raw = unsafe {
            dispatch_source_create(
                ptr::addr_of!(_dispatch_source_type_memorypressure).cast(),
                0,
                NORMAL | WARNING | CRITICAL,
                ptr::null_mut(),
            )
        };
        let source = NonNull::new(raw)?;
        unsafe {
            dispatch_set_context(raw, raw);
            dispatch_source_set_event_handler_f(raw, pressure_changed);
            dispatch_resume(raw);
        }
        Some(Self(source))
    }
}
impl Drop for Monitor {
    fn drop(&mut self) {
        unsafe {
            dispatch_source_cancel(self.0.as_ptr());
            dispatch_release(self.0.as_ptr());
        }
    }
}

pub(super) fn under_pressure() -> bool {
    LEVEL.load(Ordering::Relaxed) & (WARNING | CRITICAL) != 0
}

pub(super) fn generation() -> usize {
    TRIM.load(Ordering::Relaxed)
}
pub(super) fn queue_limits(samples: usize, bytes: usize) -> (usize, usize) {
    limits(LEVEL.load(Ordering::Relaxed), samples, bytes)
}
fn limits(level: usize, samples: usize, bytes: usize) -> (usize, usize) {
    let divisor = if level & CRITICAL != 0 {
        4
    } else if level & WARNING != 0 {
        2
    } else {
        1
    };
    ((samples / divisor).max(1), (bytes / divisor).max(1))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pressure_changes_only_queue_limits_and_always_allows_one_sample() {
        assert_eq!(limits(NORMAL, 32, 16), (32, 16));
        assert_eq!(limits(WARNING, 32, 16), (16, 8));
        assert_eq!(limits(CRITICAL, 32, 16), (8, 4));
        assert_eq!(limits(WARNING | CRITICAL, 1, 1), (1, 1));
        assert!(Monitor::start().is_some());
    }
}
