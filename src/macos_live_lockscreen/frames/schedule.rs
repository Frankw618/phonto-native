//! Timing-preserving cadence plans, original-frame sampling and bounded loop schedules.
use super::*;

/// What tidying did to a clip, reported alongside the import result.
#[derive(Clone, Copy, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct TidyOutcome {
    pub dropped_frames: usize,
    pub output_fps: f64,
    pub output_seconds: f64,
    /// Set when the kept frames were also motion-interpolated to this rate;
    /// `output_fps` and `output_seconds` then describe the interpolated output.
    #[serde(default)]
    pub interpolated_fps: Option<i32>,
    /// How many output frames the frame-rate converter generated; zero when
    /// every output frame is an original (near-target or exact decimation).
    #[serde(default)]
    pub synthesized_frames: Option<usize>,
}

/// Output timing for the frames that survive tidying, keyed by each source
/// frame's presentation time in microseconds relative to the track start.
pub(in crate::macos_live_lockscreen) struct TidyPlan {
    timing: BTreeMap<i64, (CMTime, CMTime)>,
    interpolation_safe: BTreeSet<i64>,
    uniform_cadence: bool,
    pub kept: usize,
    pub dropped: usize,
    pub output_fps: f64,
    pub output_seconds: f64,
}
impl TidyPlan {
    /// Timing for the source frame at `pts_us`, or `None` when it is dropped.
    /// One microsecond of slack covers rounding between the two passes.
    pub fn timing(&self, pts_us: i64) -> Option<(CMTime, CMTime)> {
        self.timing
            .range(pts_us - 1..=pts_us + 1)
            .next()
            .map(|(_, timing)| *timing)
    }
    pub fn outcome(&self) -> TidyOutcome {
        TidyOutcome {
            dropped_frames: self.dropped,
            output_fps: self.output_fps,
            output_seconds: self.output_seconds,
            interpolated_fps: None,
            synthesized_frames: None,
        }
    }
}

/// Output slots derived from one kept source frame: `(output index, phase)`
/// pairs in playback order, phase 0 being the source frame itself and any
/// other phase a frame interpolated towards the next kept frame.
#[derive(Clone, Debug, PartialEq)]
pub(in crate::macos_live_lockscreen) struct Segment {
    pub slots: Vec<(i64, f32)>,
}

/// A constant output grid over the preserved source timeline. Safe intervals
/// interpolate towards the next retained frame (including the loop seam);
/// unsafe intervals repeat their original without changing grid timing.
pub(in crate::macos_live_lockscreen) struct SmoothPlan {
    pub rate: i32,
    pub frames: usize,
    segments: BTreeMap<i64, Segment>,
}
impl SmoothPlan {
    #[cfg(test)]
    pub(in crate::macos_live_lockscreen) fn original_slots(&self) -> Vec<(i64, i64)> {
        self.segments
            .iter()
            .flat_map(|(&source, segment)| {
                segment
                    .slots
                    .iter()
                    .filter(|(_, phase)| *phase == 0.0)
                    .map(move |&(output, _)| (output, source))
            })
            .collect()
    }
    pub fn segment(&self, pts_us: i64) -> Option<&Segment> {
        self.segments
            .range(pts_us - 1..=pts_us + 1)
            .next()
            .map(|(_, segment)| segment)
    }
    /// A cut or held seam emits no motion requests. In that case retaining
    /// the first full-resolution surface throughout the movie is unnecessary.
    pub fn needs_seam_reference(&self) -> bool {
        self.segments
            .last_key_value()
            .is_some_and(|(_, last)| last.slots.iter().any(|(_, phase)| *phase > 0.0))
    }
    pub fn timing(&self, index: i64) -> (CMTime, CMTime) {
        unsafe { (CMTime::new(index, self.rate), CMTime::new(1, self.rate)) }
    }
    /// Output slots that need the frame-rate converter (phase not zero).
    pub fn synthesized_frames(&self) -> usize {
        self.segments
            .values()
            .flat_map(|segment| segment.slots.iter())
            .filter(|(_, phase)| *phase > 0.0)
            .count()
    }
}

/// A phase strictly inside the open unit interval as the processor demands.
/// `fraction` is already in `(0, 1)` as f64; conversion to f32 could still
/// round it onto either end, so both ends are pulled in by one ulp.
pub(in crate::macos_live_lockscreen) fn unit_phase(fraction: f64) -> f32 {
    (fraction as f32).clamp(f32::EPSILON, 1.0 - f32::EPSILON)
}

/// Proven uniform cadence near the target uses held originals on the output
/// grid, avoiding needless softening without shortening the selected span.
pub(in crate::macos_live_lockscreen) const NEAR_TARGET_FRACTION: f64 = 0.02;

pub(in crate::macos_live_lockscreen) fn smooth_plan(tidy: &TidyPlan, rate: i32) -> SmoothPlan {
    smooth_plan_selected(tidy, rate, None)
}

/// Exactly the encoder's schedule, materializing only the four boundary slots.
/// All source segments remain present so successor/seam lookup is unchanged.
pub(in crate::macos_live_lockscreen) fn smooth_boundary_plan(
    tidy: &TidyPlan,
    rate: i32,
) -> SmoothPlan {
    let frames = tidy
        .timing
        .values()
        .map(|(pts, duration)| {
            let numerator = (i128::from(pts.value) + i128::from(duration.value)) * i128::from(rate);
            let scale = i128::from(pts.timescale);
            ((numerator + scale - 1) / scale) as i64
        })
        .max()
        .unwrap_or(0);
    if frames < 4 {
        return smooth_plan(tidy, rate);
    }
    let wanted = [0, 1, frames - 2, frames - 1];
    smooth_plan_selected(tidy, rate, Some(&wanted))
}

fn selected_slots(
    first: i64,
    end: i64,
    selected: Option<&[i64]>,
) -> impl Iterator<Item = i64> + '_ {
    selected
        .into_iter()
        .flatten()
        .copied()
        .filter(move |index| *index >= first && *index < end)
        .chain((first..end).take(if selected.is_some() { 0 } else { usize::MAX }))
}

fn smooth_plan_selected(tidy: &TidyPlan, rate: i32, selected: Option<&[i64]>) -> SmoothPlan {
    let near_target = tidy.uniform_cadence
        && (tidy.output_fps - f64::from(rate)).abs() <= NEAR_TARGET_FRACTION * f64::from(rate);
    // Both operands are non-negative here.
    let ceil_div = |numerator: i128, denominator: i128| (numerator + denominator - 1) / denominator;
    let rate_wide = i128::from(rate);
    if near_target && let Some((_, &(last, duration))) = tidy.timing.last_key_value() {
        let scale = i128::from(last.timescale);
        let frames = ceil_div(
            (i128::from(last.value) + i128::from(duration.value)) * rate_wide,
            scale,
        ) as usize;
        let keys: Vec<i64> = tidy.timing.keys().copied().collect();
        let positions: Vec<i128> = tidy
            .timing
            .values()
            .map(|(pts, _)| i128::from(pts.value) * rate_wide)
            .collect();
        let mut segments: BTreeMap<i64, Segment> = keys
            .iter()
            .map(|&key| (key, Segment { slots: Vec::new() }))
            .collect();
        // Snap to the nearest original rather than shifting all later frames
        // by one grid slot. Any final grid remainder holds the final original.
        let mut nearest = 0;
        for index in selected_slots(0, frames as i64, selected) {
            let grid = i128::from(index) * scale;
            while nearest + 1 < positions.len()
                && (positions[nearest + 1] - grid).abs() <= (positions[nearest] - grid).abs()
            {
                nearest += 1;
            }
            segments
                .get_mut(&keys[nearest])
                .unwrap()
                .slots
                .push((index, 0.0));
        }
        return SmoothPlan {
            rate,
            frames,
            segments,
        };
    }
    let mut segments = BTreeMap::new();
    let mut frames = 0i64;
    let kept: Vec<(i64, CMTime, CMTime)> = tidy
        .timing
        .iter()
        .map(|(&pts_us, &(pts, duration))| (pts_us, pts, duration))
        .collect();
    for &(pts_us, pts, duration) in &kept {
        // The plan's own time base keeps every comparison in integers.
        let scale = i128::from(pts.timescale);
        let value = i128::from(pts.value);
        let first = ceil_div(value * rate_wide, scale) as i64;
        // Every kept frame owns the slots up to its successor's start; for the
        // last one the successor is the first kept frame again (wrap-around).
        let next_value = value + i128::from(duration.value);
        let end = ceil_div(next_value * rate_wide, scale) as i64;
        let interpolate = !near_target && tidy.interpolation_safe.contains(&pts_us);
        let slots: Vec<(i64, f32)> = selected_slots(first, end, selected)
            .map(|index| {
                let offset = i128::from(index) * scale - value * rate_wide;
                let phase = if offset == 0 || !interpolate {
                    0.0
                } else {
                    unit_phase(offset as f64 / (rate_wide * i128::from(duration.value)) as f64)
                };
                (index, phase)
            })
            .collect();
        frames = frames.max(end);
        segments.insert(pts_us, Segment { slots });
    }
    preserve_nearby_originals(tidy, rate, frames, &mut segments);
    SmoothPlan {
        rate,
        frames: frames as usize,
        segments,
    }
}

/// A conservative quality experiment: keep an original only when an existing
/// output slot is within 1/16 of an output interval AND 1/32 of the shorter
/// neighboring source interval. These bounds are policy, not a model accuracy
/// guarantee. Real source timing stays unchanged; no grid slots are added.
fn preserve_nearby_originals(
    tidy: &TidyPlan,
    rate: i32,
    frames: i64,
    segments: &mut BTreeMap<i64, Segment>,
) {
    if tidy.output_fps >= f64::from(rate) {
        return;
    }
    let timeline: Vec<_> = tidy.timing.iter().collect();
    let rate = i128::from(rate);
    for pair in timeline.windows(2) {
        let (&previous_key, &(previous, _)) = pair[0];
        let (&key, &(current, duration)) = pair[1];
        // Never advance an original across a protected cut, hold or loop seam.
        if !tidy.interpolation_safe.contains(&previous_key)
            || !tidy.interpolation_safe.contains(&key)
        {
            continue;
        }
        let scale = i128::from(current.timescale);
        let source = i128::from(current.value) * rate;
        let neighbor = i128::from((current.value - previous.value).min(duration.value));
        // An average upsampling rate can still contain a fast local burst.
        // Requiring a full output interval on both sides prevents collisions.
        if neighbor * rate < scale {
            continue;
        }
        let nearest = (source + scale / 2) / scale;
        if nearest < 0 || nearest >= i128::from(frames) {
            continue;
        }
        let grid = nearest * scale;
        let distance = (grid - source).abs();
        if distance == 0 || distance * 16 > scale || distance * 32 > neighbor * rate {
            continue;
        }
        let owner = if grid < source { previous_key } else { key };
        let output_index = nearest as i64;
        let Some(segment) = segments.get_mut(&owner) else {
            continue;
        };
        let Some(slot) = segment
            .slots
            .iter()
            .position(|(index, _)| *index == output_index)
        else {
            continue;
        };
        if owner == key {
            segment.slots[slot].1 = 0.0;
        } else {
            segment.slots.remove(slot);
            let destination = segments.get_mut(&key).expect("source segment was created");
            let position = destination
                .slots
                .partition_point(|(index, _)| *index < output_index);
            destination.slots.insert(position, (output_index, 0.0));
        }
    }
}

fn micros(seconds: f64) -> i64 {
    (seconds * 1_000_000.0).round() as i64
}

/// Synthetic timing fixtures treat their supplied arrays as complete images.
/// Production callers must use the decoded-pixel evidence from FrameSamples.
#[cfg(test)]
pub(in crate::macos_live_lockscreen) fn synthetic_repeat_evidence(
    signatures: &[Signature],
) -> Vec<bool> {
    std::iter::once(false)
        .chain(signatures.windows(2).map(|pair| pair[0] == pair[1]))
        .take(signatures.len())
        .collect()
}

/// Merge exact repeats into the preceding frame's hold while preserving every
/// retained source PTS, the selected boundaries and VFR holds. A fine common
/// time base keeps standard video rates and normalized edit boundaries exact;
/// positions are computed independently so rounding never accumulates.
pub(in crate::macos_live_lockscreen) fn tidy_plan(
    times: &[f64],
    signatures: &[Signature],
    nominal_fps: f64,
    speed: f64,
    selection: Range<f64>,
    exact_repeats: &[bool],
) -> TidyPlan {
    let (repeats, _) = repeated_frames(signatures);
    let visible: Vec<usize> = (0..times.len())
        .filter(|&i| {
            times[i] < selection.end
                && times.get(i + 1).copied().unwrap_or(selection.end) > selection.start
        })
        .collect();
    let kept_indices: Vec<usize> = visible
        .iter()
        .copied()
        .filter(|&i| {
            Some(&i) == visible.first()
                || !repeats[i]
                || !exact_repeats.get(i).copied().unwrap_or(false)
        })
        .collect();
    let kept = kept_indices.len();
    let dropped = visible.len() - kept;
    // The selected duration is authoritative. PTS differences cannot describe
    // a VFR final hold or a selection that ends inside its last sample.
    let span_source = (selection.end - selection.start).max(0.0);
    let span_out = span_source / speed;
    let fps = if kept > 0 && span_out > 0.0 {
        kept as f64 / span_out
    } else {
        nominal_fps
    };
    let mut timing = BTreeMap::new();
    const SCALE: i32 = 120_000_000;
    let ticks =
        |time: f64| (((time - selection.start).max(0.0) / speed) * f64::from(SCALE)).round() as i64;
    let mut spans = Vec::with_capacity(kept);
    for (position, &index) in kept_indices.iter().enumerate() {
        let start = if position == 0 {
            0
        } else {
            ticks(times[index])
        };
        let end = ticks(
            kept_indices
                .get(position + 1)
                .map_or(selection.end, |&next| times[next]),
        );
        let duration = (end - start).max(1);
        timing.insert(micros(times[index]), unsafe {
            (CMTime::new(start, SCALE), CMTime::new(duration, SCALE))
        });
        spans.push(duration as f64 / f64::from(SCALE) * speed);
    }
    // Common 90-kHz video timestamps quantize NTSC cadence into alternating
    // intervals. Allow at most one such source tick plus our own rounding,
    // and require cumulative positions to stay on the same CFR line. Merely
    // accepting each small local variation would hide real cadence drift.
    let quantization = 1.0 / 90_000.0 + 2.0 / f64::from(SCALE) * speed;
    let average_span = span_source / kept.max(1) as f64;
    let uniform_cadence = kept > 0
        && spans
            .iter()
            .all(|span| (span - average_span).abs() <= quantization)
        && timing.values().enumerate().all(|(index, (pts, _))| {
            let source_position = pts.value as f64 / f64::from(SCALE) * speed;
            (source_position - index as f64 * average_span).abs() <= quantization
        });
    let mut risky = vec![Discontinuity::None; kept];
    for (position, &index) in kept_indices.iter().enumerate() {
        let next = kept_indices[(position + 1) % kept];
        let nearby_start = position.saturating_sub(2);
        let neighboring: Vec<f64> = spans[nearby_start..(position + 3).min(kept)]
            .iter()
            .enumerate()
            .filter(|(offset, _)| nearby_start + offset != position)
            .map(|(_, span)| *span)
            .collect();
        let typical_span = median(&neighboring);
        let long_hold =
            typical_span > 0.0 && spans[position] > (3.0 * typical_span).max(typical_span + 0.08);
        risky[position] = if long_hold || exact_repeats.get(next).copied().unwrap_or(false) {
            Discontinuity::Wide
        } else {
            signatures[index].discontinuity(&signatures[next])
        };
    }
    // A two-neighbor guard prevents rapid synthesize/hold alternation around
    // a cut or occlusion. The same bounded guard spans the loop seam.
    let mut interpolation_safe = BTreeSet::new();
    for (position, &index) in kept_indices.iter().enumerate() {
        let guarded = (-2isize..=2).any(|offset| {
            let neighbor = (position as isize + offset).rem_euclid(kept as isize) as usize;
            // A small flash must not freeze the surrounding motion.
            risky[neighbor] == Discontinuity::Wide
                || (offset == 0 && risky[neighbor] == Discontinuity::Localized)
        });
        if !guarded {
            interpolation_safe.insert(micros(times[index]));
        }
    }
    TidyPlan {
        timing,
        interpolation_safe,
        uniform_cadence,
        kept,
        dropped,
        output_fps: fps,
        output_seconds: span_out,
    }
}

#[cfg(test)]
mod sparse_schedule_tests {
    use super::*;

    #[test]
    fn boundary_schedule_matches_full_schedule_across_cadence_speed_and_guards() {
        for fps in [24.0, 25.0, 60.0, 90.0, 120.0 / 1.001, 120.0, 300.0] {
            for speed in [0.25, 1.0, 2.0] {
                for rate in [30, 60, 120, 240] {
                    for variable in [false, true] {
                        let times: Vec<_> = (0..180)
                            .map(|i| {
                                let t = i as f64 / fps;
                                if variable {
                                    t + if i > 90 { 0.13 } else { 0.0 }
                                } else {
                                    (t * 90_000.0).round() / 90_000.0
                                }
                            })
                            .collect();
                        let signatures: Vec<_> = (0..180)
                            .map(|i| {
                                Signature(std::array::from_fn(|c| {
                                    ((c + i * 2 + if variable && i > 90 { 128 } else { 0 }) % 256)
                                        as u8
                                }))
                            })
                            .collect();
                        let end = times[179] + 1.0 / fps;
                        let plan =
                            tidy_plan(&times, &signatures, fps, speed, 0.0..end, &[false; 180]);
                        let full = smooth_plan(&plan, rate);
                        let sparse = smooth_boundary_plan(&plan, rate);
                        assert_eq!(sparse.frames, full.frames);
                        let last = full.frames as i64;
                        for (key, segment) in &full.segments {
                            let expected: Vec<_> = segment
                                .slots
                                .iter()
                                .copied()
                                .filter(|(index, _)| [0, 1, last - 2, last - 1].contains(index))
                                .collect();
                            assert_eq!(
                                sparse.segments[key].slots, expected,
                                "fps={fps}, speed={speed}, rate={rate}, variable={variable}, source={key}"
                            );
                        }
                        assert_eq!(
                            sparse
                                .segments
                                .values()
                                .map(|s| s.slots.len())
                                .sum::<usize>(),
                            4
                        );
                    }
                }
            }
        }
    }

    #[test]
    fn sparse_schedule_keeps_cross_segment_original_snap_and_short_outputs() {
        let timing = [
            (0, 0, 4180),
            (4180, 4180, 5820),
            (10000, 10000, 10000),
            (20000, 20000, 8000),
        ]
        .into_iter()
        .map(|(key, start, length)| {
            (key, unsafe {
                (
                    CMTime::new(start, 1_000_000),
                    CMTime::new(length, 1_000_000),
                )
            })
        })
        .collect();
        let plan = TidyPlan {
            timing,
            interpolation_safe: [0, 4180, 10000, 20000].into_iter().collect(),
            uniform_cadence: false,
            kept: 4,
            dropped: 0,
            output_fps: 4.0 / 0.028,
            output_seconds: 0.028,
        };
        let full = smooth_plan(&plan, 240);
        let sparse = smooth_boundary_plan(&plan, 240);
        assert!(full.segments[&4180].slots.contains(&(1, 0.0)));
        assert!(sparse.segments[&4180].slots.contains(&(1, 0.0)));
        assert!(
            !sparse.segments[&0]
                .slots
                .iter()
                .any(|(index, _)| *index == 1)
        );
        for frames in 0..=4 {
            let timing = if frames == 0 {
                BTreeMap::new()
            } else {
                [(0, unsafe {
                    (CMTime::new(0, 240), CMTime::new(frames, 240))
                })]
                .into_iter()
                .collect()
            };
            let plan = TidyPlan {
                timing,
                interpolation_safe: BTreeSet::new(),
                uniform_cadence: false,
                kept: usize::from(frames > 0),
                dropped: 0,
                output_fps: 240.0,
                output_seconds: frames as f64 / 240.0,
            };
            let full = smooth_plan(&plan, 240);
            let sparse = smooth_boundary_plan(&plan, 240);
            assert_eq!(sparse.frames, frames as usize);
            assert_eq!(sparse.segments, full.segments);
        }
    }

    #[test]
    #[ignore = "manual synthetic loop schedule performance comparison"]
    fn boundary_schedule_performance_comparison() {
        let count = 5400;
        let timing: BTreeMap<_, _> = (0..count)
            .map(|i| {
                ((i as f64 / 30.0 * 1_000_000.0).round() as i64, unsafe {
                    (
                        CMTime::new(i * 16_000_000, 120_000_000),
                        CMTime::new(16_000_000, 120_000_000),
                    )
                })
            })
            .collect();
        let plan = TidyPlan {
            interpolation_safe: timing.keys().copied().collect(),
            timing,
            uniform_cadence: true,
            kept: count as usize,
            dropped: 0,
            output_fps: 7.5,
            output_seconds: 720.0,
        };
        let start = std::time::Instant::now();
        let full = smooth_plan(&plan, 240);
        let full_elapsed = start.elapsed();
        let start = std::time::Instant::now();
        let sparse = smooth_boundary_plan(&plan, 240);
        let sparse_elapsed = start.elapsed();
        assert_eq!(full.frames, sparse.frames);
        let full_slots: usize = full
            .segments
            .values()
            .map(|segment| segment.slots.len())
            .sum();
        let sparse_slots: usize = sparse
            .segments
            .values()
            .map(|segment| segment.slots.len())
            .sum();
        assert_eq!(sparse_slots, 4);
        eprintln!(
            "loop boundary schedule: original_ms={:.3}, sparse_ms={:.3}, original_slots={full_slots}, sparse_slots={sparse_slots}",
            full_elapsed.as_secs_f64() * 1000.0,
            sparse_elapsed.as_secs_f64() * 1000.0
        );
    }
}
