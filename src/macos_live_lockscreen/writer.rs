//! Bounded native compression callback queue and pass-through MOV writer.
#[cfg(test)]
use super::source;
use super::transcode::{FrameTiming, encoding};
use anyhow::{Context, Result, anyhow, bail, ensure};
use objc2::rc::Retained;
use objc2_av_foundation::{
    AVAssetWriter, AVAssetWriterInput, AVAssetWriterStatus, AVFileTypeQuickTimeMovie,
    AVMediaTypeVideo,
};
use objc2_core_foundation::{CFRetained, CGAffineTransform};
use objc2_core_media::CMSampleBuffer;
use objc2_foundation::{NSString, NSURL};
use objc2_video_toolbox::VTEncodeInfoFlags;
use std::sync::{
    Arc, Condvar, Mutex,
    atomic::{AtomicUsize, Ordering},
};
use std::{
    collections::VecDeque,
    ffi::c_void,
    path::Path,
    ptr::NonNull,
    time::{Duration, Instant},
};
const MAX_QUEUED_SAMPLES: usize = 32;
const MAX_QUEUED_BYTES: usize = 16 * 1024 * 1024;

struct Weighted<T> {
    value: T,
    bytes: usize,
}

struct QueueState<T> {
    ready: VecDeque<Weighted<T>>,
    outstanding: usize,
    bytes: usize,
    peak_samples: usize,
    peak_bytes: usize,
    closed: bool,
    error: Option<String>,
    #[cfg(test)]
    waiting_producers: usize,
}

/// Includes the sample currently held by the writer. One individually oversized
/// sample is allowed only when nothing else is outstanding; no whole-movie
/// payload collection is retained. VideoToolbox/AVFoundation internal memory is
/// outside this queue and is measured separately by long-running diagnostics.
struct SampleQueue<T> {
    state: Mutex<QueueState<T>>,
    changed: Condvar,
    #[cfg(test)]
    producer_waiting: Condvar,
    max_samples: usize,
    max_bytes: usize,
}

impl<T> SampleQueue<T> {
    fn new(max_samples: usize, max_bytes: usize) -> Self {
        assert!(max_samples > 0 && max_bytes > 0);
        Self {
            state: Mutex::new(QueueState {
                ready: VecDeque::new(),
                outstanding: 0,
                bytes: 0,
                peak_samples: 0,
                peak_bytes: 0,
                closed: false,
                error: None,
                #[cfg(test)]
                waiting_producers: 0,
            }),
            changed: Condvar::new(),
            #[cfg(test)]
            producer_waiting: Condvar::new(),
            max_samples,
            max_bytes,
        }
    }

    fn push_with(&self, bytes: usize, create: impl FnOnce() -> T) -> Result<()> {
        let mut state = self.state.lock().unwrap();
        let (max_samples, max_bytes) =
            super::memory_pressure::queue_limits(self.max_samples, self.max_bytes);
        while !state.closed
            && state.error.is_none()
            && (state.outstanding >= max_samples
                || (state.outstanding > 0 && bytes > max_bytes.saturating_sub(state.bytes)))
        {
            #[cfg(test)]
            {
                state.waiting_producers += 1;
                // A separate observer signal must not wake other producers.
                self.producer_waiting.notify_all();
            }
            state = self.changed.wait(state).unwrap();
            #[cfg(test)]
            {
                state.waiting_producers -= 1;
            }
        }
        if let Some(error) = &state.error {
            bail!("{error}");
        }
        ensure!(!state.closed, "staging writer queue is closed");
        state.bytes = state
            .bytes
            .checked_add(bytes)
            .context("encoded queue byte count overflow")?;
        state.outstanding += 1;
        state.peak_samples = state.peak_samples.max(state.outstanding);
        state.peak_bytes = state.peak_bytes.max(state.bytes);
        state.ready.push_back(Weighted {
            value: create(),
            bytes,
        });
        self.changed.notify_all();
        Ok(())
    }

    fn next(&self) -> Result<Option<Weighted<T>>> {
        let mut state = self.state.lock().unwrap();
        while state.ready.is_empty() && !state.closed && state.error.is_none() {
            state = self.changed.wait(state).unwrap();
        }
        if let Some(error) = &state.error {
            bail!("{error}");
        }
        Ok(state.ready.pop_front())
    }

    fn consumed(&self, bytes: usize) {
        let mut state = self.state.lock().unwrap();
        // Production failure is published only after the writer has unwound
        // and released its live sample. Also tolerate an external failure
        // arriving while a test/future consumer is retiring its last item.
        if state.error.is_some() {
            return;
        }
        state.outstanding -= 1;
        state.bytes -= bytes;
        self.changed.notify_all();
    }

    fn close(&self) {
        self.state.lock().unwrap().closed = true;
        self.changed.notify_all();
    }

    fn fail(&self, error: String) {
        let mut state = self.state.lock().unwrap();
        if state.error.is_none() {
            state.error = Some(error);
        }
        state.ready.clear();
        state.bytes = 0;
        state.outstanding = 0;
        state.closed = true;
        self.changed.notify_all();
    }

    fn check(&self) -> Result<()> {
        if let Some(error) = &self.state.lock().unwrap().error {
            bail!("{error}");
        }
        Ok(())
    }

    fn peaks(&self) -> (usize, usize) {
        let state = self.state.lock().unwrap();
        (state.peak_samples, state.peak_bytes)
    }
}

struct OwnedSample(CFRetained<CMSampleBuffer>);
// SAFETY: the immutable compressed sample is retained before the VT callback
// returns, then ownership transfers to the only writer thread. Neither side
// mutates its media data or attachments.
unsafe impl Send for OwnedSample {}

pub(super) struct SampleSink {
    queue: Arc<SampleQueue<OwnedSample>>,
    first_error: Mutex<i32>,
    stream_error: Mutex<Option<String>>,
    dropped: AtomicUsize,
    empty_success: AtomicUsize,
}

pub(super) unsafe extern "C-unwind" fn output_callback(
    refcon: *mut c_void,
    _src_refcon: *mut c_void,
    status: i32,
    flags: VTEncodeInfoFlags,
    sample: *mut CMSampleBuffer,
) {
    if refcon.is_null() {
        return;
    }
    let sink = unsafe { &*(refcon as *const SampleSink) };
    if flags.contains(VTEncodeInfoFlags::FrameDropped) {
        sink.dropped.fetch_add(1, Ordering::Relaxed);
    }
    if status != 0 {
        let mut fe = sink.first_error.lock().unwrap();
        if *fe == 0 {
            *fe = status;
        }
        return;
    }
    if let Some(nn) = NonNull::new(sample) {
        let bytes = unsafe { nn.as_ref().total_sample_size() };
        // Reserve capacity before retaining. The callback's sample remains
        // valid while waiting; no queue mutex is held during writer I/O.
        if let Err(error) = sink
            .queue
            .push_with(bytes, || OwnedSample(unsafe { CFRetained::retain(nn) }))
        {
            let mut first = sink.stream_error.lock().unwrap();
            if first.is_none() {
                *first = Some(format!("{error:#}"));
            }
        }
    } else {
        sink.empty_success.fetch_add(1, Ordering::Relaxed);
    }
}

pub(super) struct WriterReport {
    pub frames: Vec<FrameTiming>,
    pub layers: super::media::LayerReport,
    pub work: Duration,
}

/// All AVAssetWriter access belongs to this worker, including finishWriting.
/// Dropping this owner closes input and joins naturally; it never kills native
/// work. Declare it before ActiveSession so callback production stops first.
pub(super) struct StreamingWriter {
    queue: Arc<SampleQueue<OwnedSample>>,
    worker: Option<std::thread::JoinHandle<Result<WriterReport>>>,
}

impl StreamingWriter {
    fn start(
        output: &Path,
        transform: CGAffineTransform,
        queue: Arc<SampleQueue<OwnedSample>>,
    ) -> Result<Self> {
        let path = output.to_owned();
        let consumer = Arc::clone(&queue);
        let worker = std::thread::Builder::new()
            .name("phonto-staging-writer".into())
            .spawn(move || {
                let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
                    write_stream(&path, transform, &consumer)
                }))
                .unwrap_or_else(|_| Err(anyhow!("staging writer worker panicked")));
                if let Err(error) = &result {
                    consumer.fail(format!("{error:#}"));
                }
                result
            })
            .context("starting staging writer")?;
        Ok(Self {
            queue,
            worker: Some(worker),
        })
    }

    pub(super) fn finish(mut self) -> Result<WriterReport> {
        self.queue.close();
        self.worker
            .take()
            .expect("writer joined once")
            .join()
            .map_err(|_| anyhow!("staging writer worker panicked"))?
    }
}

impl Drop for StreamingWriter {
    fn drop(&mut self) {
        self.queue.close();
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
    }
}

struct NativeWriter {
    writer: Retained<AVAssetWriter>,
    input: Retained<AVAssetWriterInput>,
}
impl NativeWriter {
    fn new(output: &Path, transform: CGAffineTransform, first: &CMSampleBuffer) -> Result<Self> {
        let media_type =
            unsafe { AVMediaTypeVideo }.context("AVMediaTypeVideo constant unavailable")?;
        let description = unsafe { first.format_description() }
            .context("first encoded sample has no format description")?;
        let url = NSURL::fileURLWithPath(&NSString::from_str(&output.to_string_lossy()));
        let file_type =
            unsafe { AVFileTypeQuickTimeMovie }.context("AVFileTypeQuickTimeMovie unavailable")?;
        let writer = unsafe { AVAssetWriter::assetWriterWithURL_fileType_error(&url, file_type) }
            .map_err(|e| anyhow!("AVAssetWriter init failed: {e:?}"))?;
        let input = unsafe {
            AVAssetWriterInput::assetWriterInputWithMediaType_outputSettings_sourceFormatHint(
                media_type,
                None,
                Some(&description),
            )
        };
        unsafe {
            input.setExpectsMediaDataInRealTime(false);
            input.setTransform(transform);
        }
        // Preserve the same rational media/movie scale as the former writer.
        let scale = unsafe { first.presentation_time_stamp() }.timescale;
        if scale > 0 {
            let media_scale = if scale >= 600 {
                scale
            } else {
                scale * ((600 + scale - 1) / scale)
            };
            unsafe {
                input.setMediaTimeScale(media_scale);
                writer.setMovieTimeScale(media_scale);
            }
        }
        unsafe { writer.addInput(&input) };
        ensure!(
            unsafe { writer.startWriting() },
            "AVAssetWriter startWriting failed: {:?}",
            unsafe { writer.error() }
        );
        unsafe { writer.startSessionAtSourceTime(first.presentation_time_stamp()) };
        Ok(Self { writer, input })
    }

    fn append(&self, sample: &CMSampleBuffer, index: usize) -> Result<()> {
        while !unsafe { self.input.isReadyForMoreMediaData() } {
            let status = unsafe { self.writer.status() };
            ensure!(
                status == AVAssetWriterStatus::Writing,
                "AVAssetWriter stopped accepting samples: {status:?}: {:?}",
                unsafe { self.writer.error() }
            );
            std::thread::sleep(Duration::from_millis(5));
        }
        ensure!(
            unsafe { self.input.appendSampleBuffer(sample) },
            "AVAssetWriterInput.appendSampleBuffer at {index} failed: {:?}",
            unsafe { self.writer.error() }
        );
        Ok(())
    }

    fn finish(self) -> Result<()> {
        unsafe { self.input.markAsFinished() };
        #[allow(deprecated)]
        let finished = unsafe { self.writer.finishWriting() };
        ensure!(
            finished && unsafe { self.writer.status() } == AVAssetWriterStatus::Completed,
            "AVAssetWriter finishWriting failed: {:?}",
            unsafe { self.writer.error() }
        );
        Ok(())
    }
}

fn write_stream(
    output: &Path,
    transform: CGAffineTransform,
    queue: &SampleQueue<OwnedSample>,
) -> Result<WriterReport> {
    let mut writer: Option<NativeWriter> = None;
    let mut frames = Vec::new();
    let mut layers = super::media::LayerInspector::default();
    let mut work = Duration::ZERO;
    while let Some(item) = queue.next()? {
        let started = Instant::now();
        objc2::rc::autoreleasepool(|_| -> Result<()> {
            let sample = &*item.value.0;
            let index = frames.len();
            ensure!(
                unsafe { sample.num_samples() } == 1,
                "encoded buffer {index} does not contain exactly one video frame"
            );
            let timing = FrameTiming {
                pts: unsafe { sample.presentation_time_stamp() },
                duration: unsafe { sample.duration() },
            };
            ensure!(
                unsafe {
                    timing.pts.seconds().is_finite()
                        && timing.duration.seconds().is_finite()
                        && timing.duration.seconds() > 0.0
                },
                "encoded frame {index} has invalid timing"
            );
            ensure!(layers.observe(sample)?, "encoder emitted a non-HEVC sample");
            if writer.is_none() {
                writer = Some(NativeWriter::new(output, transform, sample)?);
            }
            writer.as_ref().unwrap().append(sample, index)?;
            frames.push(timing);
            Ok(())
        })?;
        let bytes = item.bytes;
        drop(item);
        queue.consumed(bytes);
        work += started.elapsed();
    }
    let started = Instant::now();
    objc2::rc::autoreleasepool(|_| {
        writer
            .context("encoder produced no compressed samples")?
            .finish()
    })?;
    work += started.elapsed();
    Ok(WriterReport {
        frames,
        layers: layers.finish()?,
        work,
    })
}

impl SampleSink {
    pub(super) fn start(
        output: &Path,
        transform: CGAffineTransform,
    ) -> Result<(Box<Self>, StreamingWriter)> {
        let queue = Arc::new(SampleQueue::new(MAX_QUEUED_SAMPLES, MAX_QUEUED_BYTES));
        let sink = Box::new(SampleSink {
            queue: Arc::clone(&queue),
            first_error: Mutex::new(0),
            stream_error: Mutex::new(None),
            dropped: AtomicUsize::new(0),
            empty_success: AtomicUsize::new(0),
        });

        Ok((sink, StreamingWriter::start(output, transform, queue)?))
    }
    pub(super) fn check(&self) -> Result<()> {
        self.queue.check()
    }
    pub(super) fn peaks(&self) -> (usize, usize) {
        self.queue.peaks()
    }
    pub(super) fn validate_callbacks(&self) -> Result<()> {
        let os_error = *self.first_error.lock().unwrap();
        if os_error != 0 {
            return Err(encoding(
            format!("encoder callback failed with OSStatus {os_error}"),
            super::protocol::UserDetail::new("backend.detail.encoder_callback_failed", format!("The system video encoder reported an error (OSStatus {os_error}). The source video is unchanged. Try another selection or video.")).argument("status", os_error),
        ));
        }
        let dropped = self.dropped.load(Ordering::Relaxed);
        let empty = self.empty_success.load(Ordering::Relaxed);
        if dropped != 0 || empty != 0 {
            return Err(encoding(
                format!(
                    "encoder incomplete output: {dropped} drop flags and {empty} empty successful callbacks"
                ),
                super::protocol::UserDetail::new(
                    "backend.detail.encoder_incomplete_output",
                    "The system video encoder dropped frames or produced incomplete output, so the video was not registered.",
                ),
            ));
        }
        if let Some(error) = &*self.stream_error.lock().unwrap() {
            bail!("{error}");
        }

        Ok(())
    }
}

#[cfg(test)]
#[path = "transcode_stream_tests.rs"]
mod stream_tests;

#[cfg(test)]
mod callback_tests {
    use super::*;
    use std::ptr;
    fn sink() -> SampleSink {
        SampleSink {
            queue: Arc::new(SampleQueue::new(MAX_QUEUED_SAMPLES, MAX_QUEUED_BYTES)),
            first_error: Mutex::new(0),
            stream_error: Mutex::new(None),
            dropped: AtomicUsize::new(0),
            empty_success: AtomicUsize::new(0),
        }
    }
    #[test]
    fn null_success_and_drop_flags_are_not_silently_ignored() {
        let state = sink();
        let context = (&state as *const SampleSink).cast_mut().cast();
        unsafe {
            output_callback(
                context,
                ptr::null_mut(),
                0,
                VTEncodeInfoFlags::empty(),
                ptr::null_mut(),
            )
        };
        assert_eq!(state.empty_success.load(Ordering::Relaxed), 1);
        assert_eq!(state.dropped.load(Ordering::Relaxed), 0);
        unsafe {
            output_callback(
                context,
                ptr::null_mut(),
                0,
                VTEncodeInfoFlags::FrameDropped,
                ptr::null_mut(),
            )
        };
        assert_eq!(state.dropped.load(Ordering::Relaxed), 1);
        assert_eq!(state.empty_success.load(Ordering::Relaxed), 2);
        unsafe {
            output_callback(
                context,
                ptr::null_mut(),
                -12903,
                VTEncodeInfoFlags::empty(),
                ptr::null_mut(),
            )
        };
        assert_eq!(*state.first_error.lock().unwrap(), -12903);
        assert_eq!(state.empty_success.load(Ordering::Relaxed), 2);
    }
}
