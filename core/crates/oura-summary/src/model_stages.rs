//! Sleep stages from two trained models, averaged.
//!
//! - open_oura's classifier (`oura_analysis::ported::sleepstaging`) reads heartbeats,
//!   movement and temperature.
//! - wav2sleep ([`crate::pulse_net`]) reads heartbeat times only.
//!
//! Their probabilities are added and the most likely stage wins. On 13 laboratory nights
//! with a wristband (AAUWSS, Zenodo 16919071) the pair agreed with the expert more often
//! than either model alone. A night with too few beats, or one that neither model can
//! read, keeps Nora's own estimate.

use crate::pulse_net;
use oura_analysis::ported::sleepstaging::pipeline::{correct_beats, stage_night_default, Inputs};
use std::collections::BTreeMap;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};

const EPOCH_MS: i64 = 30_000;
/// Beats must cover at least this share of the night.
const MIN_BEAT_COVERAGE: f64 = 0.6;
/// `[age, BMI, sex]` as the classifier's "unknown". Its stages did not change with them.
const UNKNOWN_PROFILE: [f32; 3] = [30.0, -1.0, -1.0];

/// Raise when the classifier or its inputs change, so remembered nights are redone.
const CACHE_VERSION: u32 = 2;

/// The models' result per night, kept beside the database: a finished night never
/// changes, and classifying months of them on every sync would be slow. Keyed by the
/// night's data, so a night that grows is classified again.
pub(crate) struct Cache {
    path: PathBuf,
    /// Night key to one digit per epoch: 1 deep, 2 light, 3 REM, 4 wake.
    known: BTreeMap<String, String>,
    used: BTreeMap<String, String>,
}

impl Cache {
    pub(crate) fn open(db: &Path) -> Self {
        let path = db.with_extension("stages.json");
        let known = std::fs::read(&path)
            .ok()
            .and_then(|bytes| serde_json::from_slice(&bytes).ok())
            .unwrap_or_default();
        Cache { path, known, used: BTreeMap::new() }
    }

    fn get(&mut self, key: &str) -> Option<Vec<i64>> {
        let text = self.known.get(key)?;
        let stages: Vec<i64> = text.bytes().map(|b| i64::from(b) - i64::from(b'0')).collect();
        if stages.iter().any(|s| !(1..=4).contains(s)) {
            return None;
        }
        self.used.insert(key.to_owned(), text.clone());
        Some(stages)
    }

    fn put(&mut self, key: String, stages: &[i64]) {
        self.used.insert(key, stages.iter().map(|s| s.to_string()).collect());
    }

    /// Keeps the nights this run used and drops the rest. Losing the file only costs time.
    pub(crate) fn save(&self) {
        if self.used == self.known {
            return;
        }
        if let Ok(bytes) = serde_json::to_vec(&self.used) {
            let _ = std::fs::write(&self.path, bytes);
        }
    }
}

/// The ring data of one night. Times are ring time in tenths of a second.
pub(crate) struct NightSignals<'a> {
    pub start_ds: i64,
    pub end_ds: i64,
    pub start_unix_s: f64,
    /// Per packet: its time (the end of its last beat) and `(interval ms, amplitude)`.
    pub beats: &'a [(i64, Vec<(f64, f64)>)],
    /// `acm_mad` of each 30 s motion packet, in the ring's order.
    pub motion: &'a [(i64, [f32; 6])],
    /// Each temperature packet's samples, 30 s apart, the last one at the packet's time.
    pub temperature: &'a [(i64, Vec<f32>)],
}

impl NightSignals<'_> {
    fn key(&self, epochs: usize) -> String {
        let mut h = std::collections::hash_map::DefaultHasher::new();
        (CACHE_VERSION, self.start_ds, self.end_ds, epochs).hash(&mut h);
        for (ds, packet) in self.beats {
            ds.hash(&mut h);
            packet.iter().for_each(|b| (b.0.to_bits(), b.1.to_bits()).hash(&mut h));
        }
        for (ds, m) in self.motion {
            ds.hash(&mut h);
            m.iter().for_each(|x| x.to_bits().hash(&mut h));
        }
        for (ds, t) in self.temperature {
            ds.hash(&mut h);
            t.iter().for_each(|x| x.to_bits().hash(&mut h));
        }
        format!("{}-{:016x}", self.start_ds, h.finish())
    }
}

/// The night's stages (1 deep, 2 light, 3 REM, 4 wake) on Nora's 30 s grid, or `None` to
/// keep Nora's own estimate.
pub(crate) fn stages(epochs: usize, night: &NightSignals, cache: &mut Cache) -> Option<Vec<i64>> {
    let key = night.key(epochs);
    if let Some(known) = cache.get(&key).filter(|s| s.len() == epochs) {
        return Some(known);
    }
    // A panic must not reach the app: the summary call has no error path there.
    let stages = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| run(epochs, night))).ok().flatten()?;
    cache.put(key, &stages);
    Some(stages)
}

fn run(epochs: usize, night: &NightSignals) -> Option<Vec<i64>> {
    let start_ms = (night.start_unix_s * 1000.0).round() as i64;
    let length_ms = (night.end_ds - night.start_ds) * 100;
    let beats = night.beats(start_ms, start_ms + length_ms);
    if beats.iter().map(|b| i64::from(b.1)).sum::<i64>() < (length_ms as f64 * MIN_BEAT_COVERAGE) as i64 {
        return None;
    }
    let (beat_times, beat_values) = correct_beats(&beats);
    let seconds = beat_seconds(&beat_times, start_ms);
    let pulse = pulse_net::stage(&seconds, epochs);
    let ring = classify(epochs, night, start_ms, &beat_times, &beat_values);
    let stages = average(epochs, ring.as_deref(), pulse.as_deref())?;
    stages.iter().any(|s| *s != 4).then_some(stages)
}

/// Beat times in seconds since the night's start, in order, without doubles.
fn beat_seconds(times_ms: &[i64], start_ms: i64) -> Vec<f64> {
    let mut seconds: Vec<f64> = times_ms.iter().map(|t| (t - start_ms) as f64 / 1000.0).collect();
    seconds.sort_by(f64::total_cmp);
    let mut last = f64::NEG_INFINITY;
    // Compared with the beat before it, kept or not: a burst of doubles leaves one beat.
    seconds.retain(|t| {
        let keep = t - last > 0.2;
        last = *t;
        keep
    });
    seconds
}

/// The most likely stage of each epoch by the sum of both models' probabilities, which are
/// in the order wake, light, deep, REM.
fn average(epochs: usize, a: Option<&[[f32; 4]]>, b: Option<&[[f32; 4]]>) -> Option<Vec<i64>> {
    if a.is_none() && b.is_none() {
        return None;
    }
    let of = |model: Option<&[[f32; 4]]>, i: usize| model.and_then(|m| m.get(i)).copied().unwrap_or([0.0; 4]);
    Some(
        (0..epochs)
            .map(|i| {
                let (a, b) = (of(a, i), of(b, i));
                let best = (0..4).rev().max_by(|&x, &y| (a[x] + b[x]).total_cmp(&(a[y] + b[y]))).unwrap_or(0);
                [4, 2, 1, 3][best]
            })
            .collect(),
    )
}

impl NightSignals<'_> {
    /// `(start in Unix ms, interval ms, amplitude)` of every beat in the window.
    fn beats(&self, start_ms: i64, end_ms: i64) -> Vec<(u64, u16, u16)> {
        let mut packets: Vec<&(i64, Vec<(f64, f64)>)> = self.beats.iter().collect();
        packets.sort_by_key(|p| p.0);
        let mut beats = Vec::new();
        for (ds, packet) in packets {
            // Ring time only, so the epochs map back exactly whatever the clock offset.
            let mut t = start_ms + (ds - self.start_ds) * 100 - packet.iter().map(|b| b.0 as i64).sum::<i64>();
            for &(ibi, amplitude) in packet {
                if (start_ms..=end_ms).contains(&t) {
                    beats.push((t as u64, ibi.clamp(0.0, 65_535.0) as u16, amplitude.clamp(0.0, 65_535.0) as u16));
                }
                t += ibi as i64;
            }
        }
        beats
    }
}

/// open_oura's classifier on Nora's grid: probabilities of wake, light, deep and REM.
fn classify(
    epochs: usize,
    night: &NightSignals,
    start_ms: i64,
    ibi_timestamps: &[i64],
    ibi_values: &[[f32; 3]],
) -> Option<Vec<[f32; 4]>> {
    let end_ms = start_ms + (night.end_ds - night.start_ds) * 100;
    let at = |ds: i64| start_ms + (ds - night.start_ds) * 100;
    let inside = |t: i64| (start_ms..=end_ms).contains(&t);
    let mut motion: Vec<(i64, [f32; 6])> = night
        .motion
        .iter()
        .map(|(ds, m)| (at(*ds), [m[5], m[4], m[3], m[2], m[1], m[0]]))
        .filter(|(t, _)| inside(*t))
        .collect();
    motion.sort_by_key(|m| m.0);
    let mut temperature: Vec<(i64, f32)> = Vec::new();
    for (ds, samples) in night.temperature {
        for (i, value) in samples.iter().enumerate() {
            let t = at(*ds) - EPOCH_MS * (samples.len() - 1 - i) as i64;
            if inside(t) {
                temperature.push((t, *value));
            }
        }
    }
    temperature.sort_by_key(|t| t.0);
    if motion.is_empty() || temperature.is_empty() || !ibi_values.iter().any(|b| b[2] == 1.0) {
        return None;
    }
    let (acm_timestamps, acm_values): (Vec<_>, Vec<_>) = motion.into_iter().unzip();
    let (temp_timestamps, temp_values): (Vec<_>, Vec<_>) = temperature.into_iter().unzip();
    let out = stage_night_default(
        &Inputs {
            acm_values: &acm_values,
            acm_timestamps: &acm_timestamps,
            ibi_values,
            ibi_timestamps,
            temp_values: &temp_values,
            temp_timestamps: &temp_timestamps,
            scalars: UNKNOWN_PROFILE,
            bedtime: [start_ms, end_ms],
        },
        true,
        true,
    )
    .ok()?;

    // An epoch it left out counts as wake: it trims long wake from both ends of a night.
    let mut grid = vec![[1.0, 0.0, 0.0, 0.0]; epochs];
    for (row, t) in out.timestamps_ms.iter().enumerate() {
        let i = (t - start_ms + EPOCH_MS / 2).div_euclid(EPOCH_MS);
        if let Some(cell) = usize::try_from(i).ok().and_then(|i| grid.get_mut(i)) {
            // Columns: label, deep, light, REM, wake.
            let p = [4, 2, 1, 3].map(|column| out.stages.at(row, column));
            *cell = if p.iter().all(|x| x.is_finite()) {
                p
            } else {
                match out.stages.at(row, 0) as i64 {
                    1 => [0.0, 0.0, 1.0, 0.0],
                    2 => [0.0, 1.0, 0.0, 0.0],
                    3 => [0.0, 0.0, 0.0, 1.0],
                    _ => [1.0, 0.0, 0.0, 0.0],
                }
            };
        }
    }
    Some(grid)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_sum_of_both_models_decides() {
        let ring = [[0.6, 0.4, 0.0, 0.0], [0.0, 0.4, 0.6, 0.0]];
        let pulse = [[0.1, 0.8, 0.1, 0.0], [0.0, 0.1, 0.2, 0.7]];
        assert_eq!(average(2, Some(&ring), Some(&pulse)), Some(vec![2, 1]));
        assert_eq!(average(2, Some(&ring), None), Some(vec![4, 1]));
        assert_eq!(average(2, None, Some(&pulse)), Some(vec![2, 3]));
        assert_eq!(average(2, None, None), None);
    }

    #[test]
    fn beats_are_ordered_and_doubles_dropped() {
        assert_eq!(beat_seconds(&[3_000, 1_000, 1_050, 2_000], 0), vec![1.0, 2.0, 3.0]);
    }

    #[test]
    fn a_night_without_beats_keeps_the_estimate() {
        let night = NightSignals {
            start_ds: 0, end_ds: 9_000, start_unix_s: 1.76e9, beats: &[], motion: &[], temperature: &[],
        };
        let mut cache = Cache::open(&std::env::temp_dir().join("nora-no-such-night.sqlite"));
        assert_eq!(stages(30, &night, &mut cache), None);
    }

    #[test]
    fn a_remembered_night_survives_a_restart_and_unused_ones_are_dropped() {
        let db = std::env::temp_dir().join(format!("nora-stages-{}.sqlite", std::process::id()));
        let night = vec![4, 4, 1, 2, 3, 3];
        let mut first = Cache::open(&db);
        first.put("a".into(), &night);
        first.put("b".into(), &night);
        first.save();
        let mut second = Cache::open(&db);
        assert_eq!(second.get("a"), Some(night));
        assert_eq!(second.get("missing"), None);
        second.save();
        assert_eq!(Cache::open(&db).get("b"), None);
        let _ = std::fs::remove_file(db.with_extension("stages.json"));
    }
}
