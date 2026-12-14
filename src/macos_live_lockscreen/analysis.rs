//! Read-only loop suggestions. Search source PTS, then check the boundary the
//! existing encoder would actually produce for the selected editing options.
//! Only small luma signatures are retained; no movie or wallpaper files are made.
use super::{
    edit::NormalizedEdit,
    frames::{self, Signature},
    source,
};
use anyhow::{Result, ensure};
use objc2_core_media::{CMTime, CMTimeRange};
#[cfg(test)]
use std::path::Path;
use std::{cmp::Ordering, collections::BinaryHeap};

const COARSE_HZ: f64 = 30.0;
const COARSE_CELLS: usize = 48;
const KEEP_PAIRS: usize = 128;
const MAX_CANDIDATES: usize = 3;
const MIN_SCORE: f64 = 0.75;
const NMS_SECONDS: f64 = 0.25;
const MOTION_FLOOR: f64 = 0.15;

#[derive(Clone, Debug, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct LoopCandidate {
    pub start_seconds: f64,
    pub end_seconds: f64,
    pub score: f64,
    pub frames: usize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum LoopEmptyReason {
    Static,
    NoMatch,
}

#[derive(Clone, Debug)]
pub(super) struct LoopAnalysisReport {
    pub duration_seconds: f64,
    pub nominal_fps: f64,
    pub frames: usize,
    pub candidates: Vec<LoopCandidate>,
    pub reason: Option<LoopEmptyReason>,
    /// How well the selection as it stands wraps from its end to its start,
    /// on the candidates' scale; None when it is static or too short.
    pub selection_seam: Option<f64>,
}

/// Min/max lengths are source seconds; returned boundaries can be assigned to
/// NormalizedEdit without translating for speed or the track's absolute offset.
#[cfg(test)]
fn analyze(
    input: &std::path::Path,
    edit: NormalizedEdit,
    min_seconds: f64,
    max_seconds: f64,
    progress: &dyn Fn(f64),
) -> Result<LoopAnalysisReport> {
    analyze_inspected(
        &source::inspect(input)?,
        edit,
        min_seconds,
        max_seconds,
        progress,
    )
}

pub(super) fn analyze_inspected(
    input: &source::InspectedSource,
    edit: NormalizedEdit,
    min_seconds: f64,
    max_seconds: f64,
    progress: &dyn Fn(f64),
) -> Result<LoopAnalysisReport> {
    validate_lengths(min_seconds, max_seconds)?;
    let info = &input.info;
    let start = edit.start();
    let end = edit.end(info.duration_seconds);
    ensure!(
        start >= 0.0 && start < end && end <= info.duration_seconds,
        "invalid loop search window"
    );
    let range = reader_range(info, start, end);
    let samples = frames::sample_input_with_evidence(
        input.open_input()?,
        Some(range),
        edit.tidy,
        &mut |fraction| progress(0.8 * fraction),
    )?;
    input.verify()?;
    let (candidates, reason) = search_verified(
        &samples.times,
        &samples.signatures,
        &samples.exact_repeats,
        info.nominal_fps,
        edit,
        start,
        end,
        min_seconds,
        max_seconds,
        &|fraction| progress(0.8 + 0.2 * fraction),
    )?;
    let selection_seam = selection_seam_verified(
        &samples.times,
        &samples.signatures,
        &samples.exact_repeats,
        info.nominal_fps,
        edit,
        start,
        end,
    );
    input.verify()?;
    Ok(LoopAnalysisReport {
        duration_seconds: info.duration_seconds,
        nominal_fps: info.nominal_fps,
        frames: samples
            .times
            .iter()
            .filter(|&&time| time >= start && time < end)
            .count(),
        candidates,
        reason,
        selection_seam,
    })
}

/// Frame indices sampled at most `COARSE_HZ` apart from `window_start` on,
/// excluding the last frame so every sample has a successor.
fn coarse_indices(times: &[f64], window_start: f64) -> Vec<usize> {
    let mut indices = Vec::new();
    let mut next_time = window_start;
    for (index, &time) in times.iter().enumerate().take(times.len() - 1) {
        if time >= window_start && time + 1e-9 >= next_time {
            indices.push(index);
            next_time = time + 1.0 / COARSE_HZ;
        }
    }
    indices
}

/// Median motion per 1/30 s between coarse samples; None for a static clip.
fn typical_motion(times: &[f64], signatures: &[Signature], indices: &[usize]) -> Option<f64> {
    let mut motion: Vec<f64> = indices
        .windows(2)
        .map(|pair| {
            signatures[pair[0]].distance(&signatures[pair[1]])
                / ((times[pair[1]] - times[pair[0]]) * COARSE_HZ)
        })
        .filter(|distance| *distance >= MOTION_FLOOR)
        .collect();
    if motion.is_empty() {
        return None;
    }
    motion.sort_by(f64::total_cmp);
    Some(motion[motion.len() / 2].max(MOTION_FLOOR))
}

/// Scores the seam the current selection would have when it loops back on
/// itself, using the same output-boundary check as the candidates. The frame
/// after the last one is the selection's end, and playback continues at the
/// first frame.
fn selection_seam_verified(
    times: &[f64],
    signatures: &[Signature],
    exact_repeats: &[bool],
    nominal_fps: f64,
    edit: NormalizedEdit,
    window_start: f64,
    window_end: f64,
) -> Option<f64> {
    if times.len() < 2
        || times.len() != signatures.len()
        || !window_start.is_finite()
        || !window_end.is_finite()
        || window_start >= window_end
    {
        return None;
    }
    let indices = coarse_indices(times, window_start);
    if indices.len() < 3 {
        return None;
    }
    let typical = typical_motion(times, signatures, &indices)?;
    let start = times.partition_point(|time| *time < window_start);
    let end = times.partition_point(|time| *time < window_end);
    if end < start + 4 {
        return None;
    }
    let mut looped_times = times[start..end].to_vec();
    looped_times.push(window_end);
    let mut looped_signatures = signatures[start..end].to_vec();
    let continuation = times
        .get(end)
        .is_some_and(|time| (*time - window_end).abs() < 1e-6);
    looped_signatures.push(if continuation {
        signatures[end].clone()
    } else {
        signatures[start].clone()
    });
    let mut looped_repeats = exact_repeats[start..end].to_vec();
    looped_repeats.push(false);
    let cost = output_boundary_cost_verified(
        &looped_times,
        &looped_signatures,
        &looped_repeats,
        0,
        end - start,
        nominal_fps,
        edit,
        continuation,
    )?;
    Some(score(typical, cost))
}

fn reader_range(info: &source::SourceInfo, start: f64, end: f64) -> CMTimeRange {
    // Lookahead scores the excluded endpoint and its following motion step.
    // Absolute track offset belongs only in this request, never returned bounds.
    let decode_end = (end + (2.0 / info.nominal_fps).max(0.25)).min(info.duration_seconds);
    unsafe {
        CMTimeRange::new(
            info.track_start_time
                .add(CMTime::new((start * 1_000_000.0).round() as i64, 1_000_000)),
            CMTime::new(
                ((decode_end - start) * 1_000_000.0).round() as i64,
                1_000_000,
            ),
        )
    }
}

fn validate_lengths(min_seconds: f64, max_seconds: f64) -> Result<()> {
    ensure!(
        min_seconds.is_finite()
            && max_seconds.is_finite()
            && min_seconds > 0.0
            && min_seconds <= max_seconds,
        "loop lengths must be finite and satisfy 0 < min_seconds <= max_seconds"
    );
    Ok(())
}

#[derive(Clone, Debug)]
struct Pair {
    start: usize,
    end: usize,
    cost: f64,
    span: f64,
}
impl PartialEq for Pair {
    fn eq(&self, other: &Self) -> bool {
        self.cmp(other) == Ordering::Equal
    }
}
impl Eq for Pair {}
impl PartialOrd for Pair {
    fn partial_cmp(&self, other: &Self) -> Option<Ordering> {
        Some(self.cmp(other))
    }
}
impl Ord for Pair {
    fn cmp(&self, other: &Self) -> Ordering {
        self.cost
            .total_cmp(&other.cost)
            .then_with(|| other.span.total_cmp(&self.span))
            .then_with(|| self.start.cmp(&other.start))
            .then_with(|| self.end.cmp(&other.end))
    }
}
fn retain(heap: &mut BinaryHeap<Pair>, pair: Pair) {
    if heap.len() == KEEP_PAIRS && heap.peek().is_some_and(|worst| pair >= *worst) {
        return;
    }
    if heap
        .iter()
        .any(|kept| kept.start == pair.start && kept.end == pair.end)
    {
        return;
    }
    if heap.len() < KEEP_PAIRS {
        heap.push(pair);
    } else if heap.peek().is_some_and(|worst| pair < *worst) {
        heap.pop();
        heap.push(pair);
    }
}

fn coarse_signature(signature: &Signature) -> [f64; COARSE_CELLS] {
    let mut result = [0.0; COARSE_CELLS];
    for row in 0..6 {
        for column in 0..8 {
            let mut sum = 0u32;
            for y in row * 3..row * 3 + 3 {
                for x in column * 4..column * 4 + 4 {
                    sum += u32::from(signature.0[y * frames::COLUMNS + x]);
                }
            }
            result[row * 8 + column] = f64::from(sum) / 12.0;
        }
    }
    result
}
fn score(typical: f64, cost: f64) -> f64 {
    typical / (typical + cost.max(0.0))
}

fn safe_microsecond_boundaries(start: f64, end: f64) -> bool {
    // ClipEdit is normalized to microseconds before encoding. Rounding a start
    // down can expose a sliver of the previous frame; rounding an end up can
    // include the excluded endpoint as a sub-microsecond final frame. Keep
    // source-PTS coordinates, but reject pairs that cross either boundary.
    let normalized_start = (start * 1_000_000.0).round() / 1_000_000.0;
    let normalized_end = (end * 1_000_000.0).round() / 1_000_000.0;
    normalized_start + 1e-12 >= start && normalized_end <= end + 1e-12
}

/// Endpoint similarity and velocity continuity, with real elapsed time rather
/// than frame index. The units are average grey levels per 1/30 second.
fn match_cost<const N: usize>(
    a: &[f64; N],
    after_a: &[f64; N],
    b: &[f64; N],
    after_b: &[f64; N],
    dt_a: f64,
    dt_b: f64,
) -> f64 {
    let mut appearance = 0.0;
    let mut motion = 0.0;
    for index in 0..N {
        appearance += (a[index] - b[index]).abs();
        motion += ((after_a[index] - a[index]) / dt_a - (after_b[index] - b[index]) / dt_b).abs()
            / COARSE_HZ;
    }
    (appearance + 0.5 * motion) / N as f64
}
fn full_cost(times: &[f64], signatures: &[Signature], start: usize, end: usize) -> f64 {
    let as_float = |index: usize| signatures[index].0.map(f64::from);
    match_cost(
        &as_float(start),
        &as_float(start + 1),
        &as_float(end),
        &as_float(end + 1),
        times[start + 1] - times[start],
        times[end + 1] - times[end],
    )
}

#[allow(clippy::too_many_arguments)]
fn search_verified(
    times: &[f64],
    signatures: &[Signature],
    exact_repeats: &[bool],
    nominal_fps: f64,
    edit: NormalizedEdit,
    window_start: f64,
    window_end: f64,
    min_seconds: f64,
    max_seconds: f64,
    progress: &dyn Fn(f64),
) -> Result<(Vec<LoopCandidate>, Option<LoopEmptyReason>)> {
    validate_lengths(min_seconds, max_seconds)?;
    ensure!(
        times.len() == signatures.len() && times.len() == exact_repeats.len(),
        "loop signature and timestamp counts differ"
    );
    ensure!(
        nominal_fps.is_finite()
            && nominal_fps > 0.0
            && edit.speed().is_finite()
            && edit.speed() > 0.0,
        "loop analysis needs a positive finite frame rate and speed"
    );
    ensure!(
        times.iter().all(|time| time.is_finite()) && times.windows(2).all(|pair| pair[0] < pair[1]),
        "loop analysis needs increasing finite presentation timestamps"
    );
    ensure!(
        window_start.is_finite() && window_end.is_finite() && window_start < window_end,
        "loop analysis needs a finite nonempty search window"
    );
    let empty = |reason| {
        progress(1.0);
        Ok((Vec::new(), Some(reason)))
    };
    if times.len() < 4 {
        return empty(LoopEmptyReason::NoMatch);
    }
    let indices = coarse_indices(times, window_start);
    if indices.len() < 3 {
        return empty(LoopEmptyReason::NoMatch);
    }
    let Some(typical) = typical_motion(times, signatures, &indices) else {
        return empty(LoopEmptyReason::Static);
    };
    if window_end - window_start < min_seconds {
        return empty(LoopEmptyReason::NoMatch);
    }
    let coarse: Vec<_> = indices
        .iter()
        .map(|&index| coarse_signature(&signatures[index]))
        .collect();
    let mut heap = BinaryHeap::new();
    let mut lower = 1;
    let mut upper = 1;
    let refinement_radius = 1.0 / COARSE_HZ;
    // Each endpoint can move independently during refinement. Applying exact
    // duration/window limits to the coarse grid would discard valid source PTS
    // between samples (for example, frame 288 of a 144 fps two-second clip).
    let coarse_min = (min_seconds - 2.0 * refinement_radius).max(0.0);
    let coarse_max = max_seconds + 2.0 * refinement_radius;
    let coarse_end = window_end + refinement_radius;
    // Each start only compares with endpoints in its bounded time window.
    // The heap never grows beyond 128; no pair matrix is allocated.
    for start in 0..indices.len() - 1 {
        super::analysis_control::checkpoint()?;
        let time = times[indices[start]];
        if time >= window_end {
            break;
        }
        lower = lower.max(start + 1);
        while lower + 1 < indices.len() && times[indices[lower]] - time < coarse_min {
            lower += 1;
        }
        upper = upper.max(lower);
        while upper + 1 < indices.len()
            && times[indices[upper]] - time <= coarse_max
            && times[indices[upper]] <= coarse_end
        {
            upper += 1;
        }
        for end in lower..upper.min(indices.len() - 1) {
            let span = times[indices[end]] - time;
            if span < coarse_min || span > coarse_max || times[indices[end]] > coarse_end {
                continue;
            }
            let cost = match_cost(
                &coarse[start],
                &coarse[start + 1],
                &coarse[end],
                &coarse[end + 1],
                times[indices[start + 1]] - time,
                times[indices[end + 1]] - times[indices[end]],
            );
            retain(
                &mut heap,
                Pair {
                    start: indices[start],
                    end: indices[end],
                    cost,
                    span,
                },
            );
        }
        if start % 32 == 0 {
            progress(0.45 * start as f64 / indices.len() as f64);
        }
    }
    let mut refined = BinaryHeap::new();
    for pair in heap.into_sorted_vec() {
        super::analysis_control::checkpoint()?;
        let starts = times.partition_point(|time| {
            *time < (times[pair.start] - refinement_radius).max(window_start)
        })
            ..times.partition_point(|time| *time <= times[pair.start] + refinement_radius);
        let ends = times.partition_point(|time| *time < times[pair.end] - refinement_radius)
            ..times.partition_point(|time| {
                *time <= (times[pair.end] + refinement_radius).min(window_end)
            });
        for start in starts {
            super::analysis_control::checkpoint()?;
            for end in ends.clone() {
                if end <= start + 1 || end + 1 >= times.len() {
                    continue;
                }
                if times[start] < window_start || times[end] > window_end {
                    continue;
                }
                let span = times[end] - times[start];
                if span + 1e-9 < min_seconds || span > max_seconds + 1e-9 {
                    continue;
                }
                if !safe_microsecond_boundaries(times[start], times[end]) {
                    continue;
                }
                let cost = full_cost(times, signatures, start, end);
                if score(typical, cost) >= MIN_SCORE {
                    retain(
                        &mut refined,
                        Pair {
                            start,
                            end,
                            cost,
                            span,
                        },
                    );
                }
            }
        }
    }
    progress(0.65);
    let mut candidates = Vec::new();
    let mut pairs = refined.into_sorted_vec();
    pairs.dedup_by_key(|pair| (pair.start, pair.end));
    let count = pairs.len();
    for (index, pair) in pairs.into_iter().enumerate() {
        super::analysis_control::checkpoint()?;
        let selected_signatures = &signatures[pair.start..pair.end];
        // A static part of a moving video is not a useful loop discovery.
        if !selected_signatures
            .windows(2)
            .any(|pair| pair[0].distance(&pair[1]) >= MOTION_FLOOR)
        {
            continue;
        }
        if let Some(cost) = output_boundary_cost_verified(
            times,
            signatures,
            exact_repeats,
            pair.start,
            pair.end,
            nominal_fps,
            edit,
            true,
        ) {
            let quality = score(typical, pair.cost.max(cost));
            if quality >= MIN_SCORE {
                candidates.push(LoopCandidate {
                    start_seconds: times[pair.start],
                    end_seconds: times[pair.end],
                    score: quality,
                    frames: pair.end - pair.start,
                });
            }
        }
        progress(0.65 + 0.35 * (index + 1) as f64 / count.max(1) as f64);
    }
    candidates.sort_by(|a, b| {
        b.score
            .total_cmp(&a.score)
            .then_with(|| {
                (b.end_seconds - b.start_seconds).total_cmp(&(a.end_seconds - a.start_seconds))
            })
            .then_with(|| a.start_seconds.total_cmp(&b.start_seconds))
    });
    let mut result: Vec<LoopCandidate> = Vec::new();
    for candidate in candidates {
        if result.iter().any(|chosen| {
            (chosen.start_seconds - candidate.start_seconds).abs() < NMS_SECONDS
                && (chosen.end_seconds - candidate.end_seconds).abs() < NMS_SECONDS
        }) {
            continue;
        }
        result.push(candidate);
        if result.len() == MAX_CANDIDATES {
            break;
        }
    }
    progress(1.0);
    let reason = result.is_empty().then_some(LoopEmptyReason::NoMatch);
    Ok((result, reason))
}

#[derive(Clone)]
struct BoundaryFrame {
    luma: [f64; frames::CELLS],
    time: f64,
    duration: f64,
}
#[allow(clippy::too_many_arguments)]
fn output_boundary_cost_verified(
    times: &[f64],
    signatures: &[Signature],
    exact_repeats: &[bool],
    start: usize,
    end: usize,
    nominal_fps: f64,
    edit: NormalizedEdit,
    continuation: bool,
) -> Option<f64> {
    let selected_times = &times[start..end];
    let selected = &signatures[start..end];
    let mut boundary = Vec::new();
    if edit.tidy {
        // Reuse the encoder's exact timeline and interpolation guards. Unsafe
        // intervals must remain held here rather than scoring invented blends.
        let plan = frames::tidy_plan(
            selected_times,
            selected,
            nominal_fps,
            edit.speed(),
            times[start]..*times.get(end)?,
            &exact_repeats[start..end],
        );
        if let Some(rate) = edit.interpolate_fps {
            let smooth = frames::smooth_boundary_plan(&plan, rate);
            if smooth.frames < 4 {
                return None;
            }
            let wanted = [0, 1, smooth.frames as i64 - 2, smooth.frames as i64 - 1];
            let kept: Vec<_> = selected_times
                .iter()
                .enumerate()
                .filter_map(|(index, time)| {
                    smooth
                        .segment((time * 1_000_000.0).round() as i64)
                        .map(|segment| (index, segment))
                })
                .collect();
            for output_index in wanted {
                for (position, &(index, segment)) in kept.iter().enumerate() {
                    if let Some(&(_, phase)) =
                        segment.slots.iter().find(|(slot, _)| *slot == output_index)
                    {
                        let mut luma = selected[index].0.map(f64::from);
                        if phase > 0.0 {
                            // Exact output timing, approximate low-resolution
                            // luma motion. Suggestions still need preview;
                            // analysis never renders or encodes optical flow.
                            // The last kept frame interpolates back to the
                            // first one, exactly as the encoder wraps the tail.
                            let next = kept.get(position + 1).unwrap_or(&kept[0]).0;
                            for (cell, value) in luma.iter_mut().enumerate() {
                                *value +=
                                    (f64::from(selected[next].0[cell]) - *value) * f64::from(phase);
                            }
                        }
                        boundary.push(BoundaryFrame {
                            luma,
                            time: output_index as f64 / f64::from(rate),
                            duration: 1.0 / f64::from(rate),
                        });
                        break;
                    }
                }
            }
        } else {
            let kept: Vec<_> = selected_times
                .iter()
                .enumerate()
                .filter_map(|(index, time)| {
                    plan.timing((time * 1_000_000.0).round() as i64)
                        .map(|timing| (index, timing))
                })
                .collect();
            if kept.len() < 4 {
                return None;
            }
            for position in [0, 1, kept.len() - 2, kept.len() - 1] {
                let (index, (pts, duration)) = kept[position];
                boundary.push(BoundaryFrame {
                    luma: selected[index].0.map(f64::from),
                    time: unsafe { pts.seconds() },
                    duration: unsafe { duration.seconds() },
                });
            }
        }
    } else {
        if end - start < 4 {
            return None;
        }
        for index in [start, start + 1, end - 2, end - 1] {
            boundary.push(BoundaryFrame {
                luma: signatures[index].0.map(f64::from),
                time: (times[index] - times[start]) / edit.speed(),
                duration: (times[index + 1] - times[index]) / edit.speed(),
            });
        }
    }
    if boundary.len() != 4 {
        return None;
    }
    let [first, second, penultimate, last] = boundary.as_slice() else {
        return None;
    };
    let dt_start = second.time - first.time;
    let dt_end = last.time - penultimate.time;
    if [dt_start, dt_end, last.duration]
        .iter()
        .any(|dt| !dt.is_finite() || *dt <= 0.0)
    {
        return None;
    }
    if edit.tidy && edit.interpolate_fps.is_none() && continuation {
        let final_signature = Signature(last.luma.map(|value| value as u8));
        if !final_signature.interpolation_risky(&signatures[start]) {
            // Mixed holds already change apparent velocity inside the source.
            // Compare the loop's first image with the real excluded endpoint
            // instead of penalizing that existing cadence. Source refinement
            // still checks neighboring motion; hard cuts retain the stricter
            // rendered-boundary score below. A fabricated loop endpoint may
            // never authorize this continuity comparison.
            return Some(
                signatures[start].distance(signatures.get(end)?)
                    / (last.duration * COARSE_HZ * edit.speed()),
            );
        }
    }
    let mut error = 0.0;
    for index in 0..frames::CELLS {
        let before = (last.luma[index] - penultimate.luma[index]) / dt_end;
        let seam = (first.luma[index] - last.luma[index]) / last.duration;
        let after = (second.luma[index] - first.luma[index]) / dt_start;
        error += 0.5 * ((seam - before).abs() + (seam - after).abs());
    }
    Some(error / (frames::CELLS as f64 * COARSE_HZ * edit.speed()))
}

// These wrappers are only for logical signature fixtures. Real media analysis
// always supplies independently verified decoded-pixel repeat evidence.
#[cfg(test)]
#[allow(clippy::too_many_arguments)]
fn search(
    times: &[f64],
    signatures: &[Signature],
    nominal_fps: f64,
    edit: NormalizedEdit,
    window_start: f64,
    window_end: f64,
    min_seconds: f64,
    max_seconds: f64,
    progress: &dyn Fn(f64),
) -> Result<(Vec<LoopCandidate>, Option<LoopEmptyReason>)> {
    search_verified(
        times,
        signatures,
        &frames::synthetic_repeat_evidence(signatures),
        nominal_fps,
        edit,
        window_start,
        window_end,
        min_seconds,
        max_seconds,
        progress,
    )
}

#[cfg(test)]
fn selection_seam(
    times: &[f64],
    signatures: &[Signature],
    nominal_fps: f64,
    edit: NormalizedEdit,
    window_start: f64,
    window_end: f64,
) -> Option<f64> {
    selection_seam_verified(
        times,
        signatures,
        &frames::synthetic_repeat_evidence(signatures),
        nominal_fps,
        edit,
        window_start,
        window_end,
    )
}

#[cfg(test)]
fn output_boundary_cost(
    times: &[f64],
    signatures: &[Signature],
    start: usize,
    end: usize,
    nominal_fps: f64,
    edit: NormalizedEdit,
) -> Option<f64> {
    output_boundary_cost_verified(
        times,
        signatures,
        &frames::synthetic_repeat_evidence(signatures),
        start,
        end,
        nominal_fps,
        edit,
        true,
    )
}

#[cfg(test)]
#[path = "analysis_tests.rs"]
mod tests;

#[cfg(test)]
mod protection_tests {
    use super::*;

    #[test]
    fn loop_score_uses_the_same_held_cut_as_the_encoder() {
        let times = [0.0, 0.25, 0.5, 0.75, 1.0];
        let signatures = [0, 0, 200, 200, 0].map(|level| Signature([level; frames::CELLS]));
        let edit = NormalizedEdit {
            tidy: true,
            interpolate_fps: Some(120),
            ..NormalizedEdit::full()
        };
        let cost = output_boundary_cost(&times, &signatures, 0, 4, 4.0, edit).unwrap();
        // Both neighboring frames hold. The seam is the actual 200-level
        // discontinuity over one 120-fps interval, not a synthetic fade.
        assert!((cost - 800.0).abs() < 1e-6, "{cost}");
    }
}
