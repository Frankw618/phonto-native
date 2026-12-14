use super::*;
use crate::macos_live_lockscreen::{api, edit::EditInput, protocol};
use std::{
    io::{self, Write},
    sync::{Arc, Mutex},
};
struct Capture(Arc<Mutex<Vec<u8>>>);
impl Write for Capture {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.lock().unwrap().extend_from_slice(bytes);
        Ok(bytes.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
#[test]
fn loop_api_reports_candidates_without_changing_source_or_fixture_catalog() {
    let f = Fixture::new();
    let original = include_bytes!("../../tests/fixtures/media/loop-6s.mp4");
    fs::write(&f.source, original).unwrap();
    let manifest = fs::read(&f.paths.manifest).unwrap();
    let selection = fs::read(&f.paths.selection).unwrap();
    let bytes = Arc::new(Mutex::new(Vec::new()));
    let reporter = protocol::Reporter::with_writer(true, Box::new(Capture(bytes.clone())));
    let inspections = source::INSPECTION_COUNT.get();
    api::analyze_loop_at(
        &f.source,
        EditInput {
            start: Some(1.0),
            end: Some(5.0),
            speed: Some(0.5),
            ..Default::default()
        },
        1.5,
        3.5,
        &reporter,
    )
    .unwrap();
    assert_eq!(source::INSPECTION_COUNT.get() - inspections, 1);
    let events: Vec<Value> = String::from_utf8(bytes.lock().unwrap().clone())
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    for event in &events {
        protocol::validate_wire_value(event).unwrap();
    }
    let result = events.last().unwrap();
    assert_eq!(result["command"], "loop_analysis");
    assert_eq!(events.iter().filter(|v| v["type"] == "result").count(), 1);
    assert!(!result["candidates"].as_array().unwrap().is_empty());
    for candidate in result["candidates"].as_array().unwrap() {
        assert!(
            candidate["start_seconds"].as_f64().unwrap() >= 1.0
                && candidate["end_seconds"].as_f64().unwrap() <= 5.0
        );
    }
    assert_eq!(fs::read(&f.source).unwrap(), original);
    assert_eq!(fs::read(&f.paths.manifest).unwrap(), manifest);
    assert_eq!(fs::read(&f.paths.selection).unwrap(), selection);
    assert!(!f.paths.state.exists());
}
#[test]
fn loop_wire_rejects_invalid_candidates_and_empty_reason() {
    let valid: Value = serde_json::from_str(include_str!(
        "../../tests/fixtures/protocol/loop-analysis.json"
    ))
    .unwrap();
    protocol::validate_wire_value(&valid).unwrap();
    for (key, value) in [
        ("start_seconds", json!(-1)),
        ("end_seconds", json!(7)),
        ("score", json!(1.1)),
        ("frames", json!(1)),
    ] {
        let mut bad = valid.clone();
        bad["candidates"][0][key] = value;
        assert!(protocol::validate_wire_value(&bad).is_err(), "{key}");
    }
    for seam in [json!(1.5), json!(-0.1), json!("high")] {
        let mut bad = valid.clone();
        bad["selection_seam"] = seam;
        assert!(protocol::validate_wire_value(&bad).is_err());
    }
    let mut without_seam = valid.clone();
    without_seam["selection_seam"] = json!(null);
    protocol::validate_wire_value(&without_seam).unwrap();
    let mut empty = valid.clone();
    empty["candidates"] = json!([]);
    assert!(protocol::validate_wire_value(&empty).is_err());
    empty["reason"] = json!("no_match");
    protocol::validate_wire_value(&empty).unwrap();
    let mut missing = valid.clone();
    missing.as_object_mut().unwrap().remove("frames");
    assert!(protocol::validate_wire_value(&missing).is_err());
}
#[test]
fn loop_length_errors_are_explained_before_opening_source() {
    let reporter = protocol::Reporter::with_writer(true, Box::new(io::sink()));
    for (min, max) in [(0.0, 30.0), (3.0, 2.0), (f64::NAN, 3.0)] {
        let error = api::analyze_loop_at(
            Path::new("/not-a-video"),
            EditInput::default(),
            min,
            max,
            &reporter,
        )
        .unwrap_err();
        assert_eq!(protocol::code(&error), "invalid_input");
        assert!(protocol::detail(&error).is_some());
    }
}
