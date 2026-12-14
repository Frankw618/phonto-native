//! Bounded payload ownership and pass-through writer regressions.
use super::super::transcode::validate_frame_timings;
use super::*;
use objc2_av_foundation::AVAssetReaderStatus;
use std::sync::mpsc;

fn wait_for_blocked_producer<T>(queue: &SampleQueue<T>) {
    let (state, _) = queue
        .producer_waiting
        .wait_timeout_while(
            queue.state.lock().unwrap(),
            Duration::from_secs(2),
            |state| state.waiting_producers == 0,
        )
        .unwrap();
    assert!(
        state.waiting_producers > 0,
        "producer did not enter the queue's backpressure wait"
    );
}

#[test]
fn streaming_queue_backpressure_includes_the_consumers_live_sample() {
    let queue = Arc::new(SampleQueue::new(2, 100));
    queue.push_with(60, || 1).unwrap();
    let current = queue.next().unwrap().unwrap();
    let (sent, received) = mpsc::channel();
    let producer = {
        let queue = Arc::clone(&queue);
        std::thread::spawn(move || {
            queue.push_with(60, || 2).unwrap();
            sent.send(()).unwrap();
        })
    };
    wait_for_blocked_producer(&queue);
    assert!(received.try_recv().is_err());
    assert_eq!(queue.peaks(), (1, 60));
    assert_eq!(current.value, 1);
    queue.consumed(current.bytes);
    received.recv_timeout(Duration::from_secs(2)).unwrap();
    producer.join().unwrap();
    queue.close();
    let second = queue.next().unwrap().unwrap();
    assert_eq!(second.value, 2);
    queue.consumed(second.bytes);
    assert!(queue.next().unwrap().is_none());
    assert_eq!(queue.peaks(), (1, 60));
}

#[test]
fn streaming_queue_allows_one_oversized_sample_and_wakes_blocked_producers_on_error() {
    let queue = Arc::new(SampleQueue::new(2, 100));
    queue.push_with(200, || 1).unwrap();
    let current = queue.next().unwrap().unwrap();
    let (sent, received) = mpsc::channel();
    let producer = {
        let queue = Arc::clone(&queue);
        std::thread::spawn(move || {
            sent.send(queue.push_with(1, || 2).map_err(|e| e.to_string()))
                .unwrap();
        })
    };
    wait_for_blocked_producer(&queue);
    assert!(received.try_recv().is_err());
    queue.fail("synthetic disk failure".into());
    // Failure resets accounting and releases all queued ownership; a live
    // consumer retiring afterward must not underflow the counters.
    queue.consumed(current.bytes);
    let error = received
        .recv_timeout(Duration::from_secs(2))
        .unwrap()
        .unwrap_err();
    assert!(error.contains("synthetic disk failure"));
    producer.join().unwrap();
    assert!(queue.next().is_err());
    assert_eq!(queue.peaks(), (1, 200));
    assert_eq!(queue.state.lock().unwrap().outstanding, 0);
}

#[test]
fn streaming_queue_many_payloads_have_bounded_live_storage_and_drain_on_close() {
    const COUNT: usize = 4096;
    const BYTES: usize = 64 * 1024;
    let queue: Arc<SampleQueue<Vec<u8>>> = Arc::new(SampleQueue::new(3, 4 * BYTES));
    let consumer = {
        let queue = Arc::clone(&queue);
        std::thread::spawn(move || {
            let mut received = 0;
            while let Some(item) = queue.next().unwrap() {
                assert_eq!(item.value[0], received as u8);
                assert_eq!(item.value.len(), BYTES);
                let bytes = item.bytes;
                drop(item);
                queue.consumed(bytes);
                received += 1;
                if received % 7 == 0 {
                    std::thread::yield_now();
                }
            }
            received
        })
    };
    for index in 0..COUNT {
        queue.push_with(BYTES, || vec![index as u8; BYTES]).unwrap();
    }
    queue.close();
    assert_eq!(consumer.join().unwrap(), COUNT);
    let (samples, bytes) = queue.peaks();
    assert!(samples <= 3 && bytes <= 3 * BYTES);
    assert_eq!(queue.state.lock().unwrap().bytes, 0);
    assert!(queue.push_with(1, || vec![0]).is_err());
}

fn compressed_fixture() -> source::CompressedVideoInput {
    let path =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/media/diagnostic-main10.mp4");
    let input = source::open_compressed_input(&path).unwrap();
    assert!(unsafe { input.reader.startReading() });
    input
}

fn next_media_sample(input: &source::CompressedVideoInput) -> Retained<CMSampleBuffer> {
    // AVAssetReader can emit a leading empty edit/event buffer. It has no
    // format or payload and is not one of this fixture's twelve video frames.
    while let Some(sample) = unsafe { input.output.copyNextSampleBuffer() } {
        if unsafe { sample.num_samples() } == 0 {
            continue;
        }
        assert_eq!(unsafe { sample.num_samples() }, 1);
        assert!(unsafe { sample.data_buffer() }.is_some());
        return sample;
    }
    panic!(
        "fixture ended before the requested media sample: {:?}",
        unsafe { input.reader.status() }
    );
}

fn identity_transform() -> CGAffineTransform {
    CGAffineTransform {
        a: 1.0,
        b: 0.0,
        c: 0.0,
        d: 1.0,
        tx: 0.0,
        ty: 0.0,
    }
}

#[test]
fn streaming_writer_preserves_compressed_payload_timing_and_layer_counts() {
    let input = compressed_fixture();
    let directory = tempfile::tempdir().unwrap();
    let output = directory.path().join("streamed.mov");
    // Tight limits exercise backpressure without any video re-encoding.
    let queue = Arc::new(SampleQueue::new(2, 4096));
    let writer = StreamingWriter::start(&output, identity_transform(), Arc::clone(&queue)).unwrap();
    let mut expected = Vec::new();
    let mut source_bytes = Vec::new();
    let mut largest_sample = 0;
    while let Some(sample) = unsafe { input.output.copyNextSampleBuffer() } {
        if unsafe { sample.num_samples() } == 0 {
            continue;
        }
        expected.push(FrameTiming {
            pts: unsafe { sample.presentation_time_stamp() },
            duration: unsafe { sample.duration() },
        });
        source_bytes.push(payload(&sample));
        let bytes = unsafe { sample.total_sample_size() };
        largest_sample = largest_sample.max(bytes);
        queue
            .push_with(bytes, || OwnedSample(sample.into()))
            .unwrap();
    }
    let written = writer.finish().unwrap();
    validate_frame_timings(&expected, &written.frames).unwrap();
    assert_eq!(written.frames.len(), 12);
    let actual = source::open_compressed_input(&output).unwrap();
    assert!(unsafe { actual.reader.startReading() });
    let mut actual_bytes = Vec::new();
    let mut actual_timing = Vec::new();
    while let Some(sample) = unsafe { actual.output.copyNextSampleBuffer() } {
        if unsafe { sample.num_samples() } > 0 {
            actual_bytes.push(payload(&sample));
            actual_timing.push(FrameTiming {
                pts: unsafe { sample.presentation_time_stamp() },
                duration: unsafe { sample.duration() },
            });
        }
    }
    validate_frame_timings(&expected, &actual_timing).unwrap();
    assert_eq!(
        actual_bytes, source_bytes,
        "pass-through mux changed encoded bytes"
    );
    let layers = super::super::media::layer_report(&output).unwrap().unwrap();
    assert_eq!(layers.vcl_counts, written.layers.vcl_counts);
    assert!(queue.peaks().0 <= 2);
    assert!(queue.peaks().1 <= 4096.max(largest_sample));
}

fn payload(sample: &CMSampleBuffer) -> Vec<u8> {
    let block = unsafe { sample.data_buffer() }.unwrap();
    let mut bytes = vec![0; unsafe { block.data_length() }];
    assert_eq!(
        unsafe {
            block.copy_data_bytes(
                0,
                bytes.len(),
                NonNull::new(bytes.as_mut_ptr().cast()).unwrap(),
            )
        },
        0
    );
    bytes
}

#[test]
fn streaming_writer_native_failure_releases_the_producer_and_joins() {
    let input = compressed_fixture();
    let sample = next_media_sample(&input);
    let directory = tempfile::tempdir().unwrap();
    // Passing a directory as the movie destination fails independently of
    // permissions and disk capacity; no real library or user path is touched.
    let queue = Arc::new(SampleQueue::new(1, 1));
    let writer =
        StreamingWriter::start(directory.path(), identity_transform(), Arc::clone(&queue)).unwrap();
    let bytes = unsafe { sample.total_sample_size() };
    queue
        .push_with(bytes, || OwnedSample(sample.clone().into()))
        .unwrap();
    let blocked_error = queue
        .push_with(bytes, || OwnedSample(sample.into()))
        .unwrap_err();
    assert!(
        blocked_error.to_string().contains("AVAssetWriter"),
        "{blocked_error:#}"
    );
    let writer_error = writer
        .finish()
        .err()
        .expect("directory destination must fail");
    assert!(
        writer_error.to_string().contains("AVAssetWriter"),
        "{writer_error:#}"
    );
    assert!(queue.check().is_err());
}

#[test]
fn streaming_writer_early_owner_drop_finishes_all_accepted_samples() {
    let input = compressed_fixture();
    let directory = tempfile::tempdir().unwrap();
    let output = directory.path().join("drained.mov");
    let queue = Arc::new(SampleQueue::new(2, 4096));
    let writer = StreamingWriter::start(&output, identity_transform(), Arc::clone(&queue)).unwrap();
    let mut expected = Vec::new();
    for _ in 0..6 {
        let sample = next_media_sample(&input);
        expected.push(payload(&sample));
        queue
            .push_with(unsafe { sample.total_sample_size() }, || {
                OwnedSample(sample.into())
            })
            .unwrap();
    }
    // Mirrors an encoding error after native callback production has stopped.
    // Drop must finish and join the accepted staging work before returning.
    drop(writer);
    queue.check().unwrap();
    assert_eq!(queue.state.lock().unwrap().outstanding, 0);
    let actual = source::open_compressed_input(&output).unwrap();
    assert!(unsafe { actual.reader.startReading() });
    let mut bytes = Vec::new();
    while let Some(sample) = unsafe { actual.output.copyNextSampleBuffer() } {
        if unsafe { sample.num_samples() } > 0 {
            bytes.push(payload(&sample));
        }
    }
    assert_eq!(bytes, expected);
    assert_eq!(
        unsafe { actual.reader.status() },
        AVAssetReaderStatus::Completed
    );
}

#[test]
fn hevc_description_cache_still_inspects_every_samples_nals() {
    let input = compressed_fixture();
    let sample = next_media_sample(&input);
    let mut inspector = super::super::media::LayerInspector::default();
    assert!(inspector.observe(&sample).unwrap());
    assert!(inspector.observe(&sample).unwrap());
    assert_eq!(inspector.description_parses, 1);
    let layers = inspector.finish().unwrap();
    assert_eq!(layers.vcl_counts.iter().sum::<u64>(), 2);
}

#[test]
fn hevc_description_cache_rejects_a_changed_sample_configuration() {
    let first = compressed_fixture();
    let sample = next_media_sample(&first);
    let mut inspector = super::super::media::LayerInspector::default();
    assert!(inspector.observe(&sample).unwrap());
    let changed = source::open_compressed_input(
        &Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/media/diagnostic-main8.mp4"),
    )
    .unwrap();
    assert!(unsafe { changed.reader.startReading() });
    let sample = next_media_sample(&changed);
    assert!(
        inspector
            .observe(&sample)
            .unwrap_err()
            .to_string()
            .contains("configuration changes")
    );
}
