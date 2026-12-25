//! Sleep stages from open_oura's trained classifier, combined with Nora's own estimate.
//!
//! The classifier (`oura_analysis::ported::sleepstaging`) tells deep, REM and light apart
//! far better than Nora's rules, but on its own it calls too many short stretches wake.
//! Nora's rules hold the total closer, yet miss long quiet stretches awake in bed. So:
//!
//! - an epoch is awake when Nora's rules say so, when it lies in one of the classifier's
//!   wake stretches of [`LONG_WAKE_EPOCHS`] or more, or before the classifier's first sleep;
//! - every other epoch takes the classifier's most likely sleep stage.
//!
//! Checked on very few Ring 4 nights, so treat the stages as estimates. Anything the
//! classifier can't handle falls back to Nora's estimate unchanged.

use oura_analysis::ported::sleepstaging::pipeline::{correct_beats, stage_night_default, Inputs};
use std::collections::BTreeMap;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};

/// Ten minutes of 30 s epochs.
const LONG_WAKE_EPOCHS: usize = 20;
const EPOCH_MS: i64 = 30_000;
const WAKE: i64 = 4;
/// `[age, BMI, sex]` as the classifier's "unknown". Its stages did not change with them.
const UNKNOWN_PROFILE: [f32; 3] = [30.0, -1.0, -1.0];

/// Raise when the classifier or its inputs change, so remembered nights are redone.
const CACHE_VERSION: u32 = 1;

/// One classifier epoch: its label (1 deep, 2 light, 3 REM, 4 wake, 0 none) and its most
/// likely sleep stage (1 to 3, 0 none) whatever the label.
#[derive(Clone, Copy, Debug, PartialEq)]
struct ModelEpoch {
    label: i64,
    sleep: i64,
}

/// The classifier's result per night, kept beside the database: a finished night never
/// changes, and classifying months of them on every sync would be slow. Keyed by the
/// night's data, so a night that grows is classified again.
pub(crate) struct Cache {
    path: PathBuf,
    /// Night key to two digits per epoch: label, sleep stage.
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

    fn get(&mut self, key: &str) -> Option<Vec<ModelEpoch>> {
        let text = self.known.get(key)?;
        let digits: Vec<i64> = text.bytes().map(|b| i64::from(b) - i64::from(b'0')).collect();
        if digits.len() % 2 != 0 || digits.iter().any(|d| !(0..=4).contains(d)) {
            return None;
        }
        self.used.insert(key.to_owned(), text.clone());
        Some(digits.chunks_exact(2).map(|d| ModelEpoch { label: d[0], sleep: d[1] }).collect())
    }

    fn put(&mut self, key: String, model: &[ModelEpoch]) {
        let text = model.iter().map(|e| format!("{}{}", e.label, e.sleep)).collect();
        self.used.insert(key, text);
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

/// Nora's estimate improved by the classifier, or `None` to keep the estimate as it is.
pub(crate) fn improve(estimated: &[i64], night: &NightSignals, cache: &mut Cache) -> Option<Vec<i64>> {
    let key = night.key(estimated.len());
    let model = match cache.get(&key).filter(|m| m.len() == estimated.len()) {
        Some(model) => model,
        None => {
            // A panic must not reach the app: the summary call has no error path there.
            let model =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| classify(night, estimated.len())))
                    .ok()
                    .flatten()?;
            cache.put(key, &model);
            model
        }
    };
    combine(estimated, &model)
}

/// Runs the classifier and lays its epochs on Nora's 30 s grid.
fn classify(night: &NightSignals, epochs: usize) -> Option<Vec<ModelEpoch>> {
    let start_ms = (night.start_unix_s * 1000.0).round() as i64;
    let end_ms = start_ms + (night.end_ds - night.start_ds) * 100;
    // Ring time only, so the epochs map back exactly whatever the clock offset.
    let at = |ds: i64| start_ms + (ds - night.start_ds) * 100;
    let inside = |t: i64| (start_ms..=end_ms).contains(&t);

    let mut packets: Vec<&(i64, Vec<(f64, f64)>)> = night.beats.iter().collect();
    packets.sort_by_key(|p| p.0);
    let mut beats: Vec<(u64, u16, u16)> = Vec::new();
    for (ds, packet) in packets {
        let mut t = at(*ds) - packet.iter().map(|b| b.0 as i64).sum::<i64>();
        for &(ibi, amplitude) in packet {
            if inside(t) {
                beats.push((t as u64, ibi.clamp(0.0, 65_535.0) as u16, amplitude.clamp(0.0, 65_535.0) as u16));
            }
            t += ibi as i64;
        }
    }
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
    if beats.is_empty() || motion.is_empty() || temperature.is_empty() {
        return None;
    }

    let (ibi_timestamps, ibi_values) = correct_beats(&beats);
    if !ibi_values.iter().any(|b| b[2] == 1.0) {
        return None;
    }
    let (acm_timestamps, acm_values): (Vec<_>, Vec<_>) = motion.into_iter().unzip();
    let (temp_timestamps, temp_values): (Vec<_>, Vec<_>) = temperature.into_iter().unzip();
    let out = stage_night_default(
        &Inputs {
            acm_values: &acm_values,
            acm_timestamps: &acm_timestamps,
            ibi_values: &ibi_values,
            ibi_timestamps: &ibi_timestamps,
            temp_values: &temp_values,
            temp_timestamps: &temp_timestamps,
            scalars: UNKNOWN_PROFILE,
            bedtime: [start_ms, end_ms],
        },
        true,
        true,
    )
    .ok()?;

    let none = ModelEpoch { label: 0, sleep: 0 };
    let mut grid = vec![none; epochs];
    for (row, t) in out.timestamps_ms.iter().enumerate() {
        let i = (t - start_ms + EPOCH_MS / 2).div_euclid(EPOCH_MS);
        if let Some(cell) = usize::try_from(i).ok().and_then(|i| grid.get_mut(i)) {
            let label = out.stages.at(row, 0);
            cell.label = if (1.0..=4.0).contains(&label) { label as i64 } else { 0 };
            let p = [out.stages.at(row, 1), out.stages.at(row, 2), out.stages.at(row, 3)];
            cell.sleep = if p.iter().all(|x| x.is_finite()) {
                (0..3).max_by(|&a, &b| p[a].total_cmp(&p[b])).map_or(0, |i| i as i64 + 1)
            } else {
                0
            };
        }
    }
    Some(grid)
}

/// The rule in the module notes. `None` when the classifier found no sleep at all.
fn combine(estimated: &[i64], model: &[ModelEpoch]) -> Option<Vec<i64>> {
    let first_sleep = model.iter().position(|e| (1..=3).contains(&e.label))?;
    let mut awake = vec![false; model.len()];
    // Only a wait the classifier actually scored: epochs without a label prove nothing.
    for (i, e) in model[..first_sleep].iter().enumerate() {
        awake[i] = e.label == WAKE;
    }
    let mut i = 0;
    while i < model.len() {
        let run = model[i..].iter().take_while(|e| e.label == WAKE).count();
        if run >= LONG_WAKE_EPOCHS {
            awake[i..i + run].fill(true);
        }
        i += run.max(1);
    }
    Some(
        estimated
            .iter()
            .enumerate()
            .map(|(i, &own)| {
                if !(1..=3).contains(&own) {
                    return own;
                }
                let Some(e) = model.get(i) else { return own };
                if awake[i] {
                    return WAKE;
                }
                if e.label == 0 || e.sleep == 0 { own } else { e.sleep }
            })
            .collect(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn epoch(label: i64) -> ModelEpoch {
        ModelEpoch { label, sleep: if (1..=3).contains(&label) { label } else { 2 } }
    }

    fn epochs(runs: &[(i64, usize)]) -> Vec<ModelEpoch> {
        runs.iter().flat_map(|&(l, n)| std::iter::repeat(epoch(l)).take(n)).collect()
    }

    #[test]
    fn stages_come_from_the_classifier_and_wake_from_both() {
        let mut own = vec![2i64; 100];
        own[90..].fill(4);
        let out = combine(&own, &epochs(&[(1, 40), (3, 60)])).unwrap();
        assert!(out[..40].iter().all(|&s| s == 1));
        assert!(out[40..90].iter().all(|&s| s == 3));
        assert!(out[90..].iter().all(|&s| s == 4), "Nora's own wake is kept");
    }

    #[test]
    fn only_long_wake_stretches_of_the_classifier_count() {
        let own = vec![2i64; 100];
        let short = combine(&own, &epochs(&[(2, 40), (4, 19), (2, 41)])).unwrap();
        assert!(short.iter().all(|&s| s == 2), "a short flicker stays asleep");
        let long = combine(&own, &epochs(&[(2, 40), (4, 20), (2, 40)])).unwrap();
        assert_eq!(long.iter().filter(|&&s| s == 4).count(), 20);
    }

    #[test]
    fn time_before_first_sleep_is_awake() {
        let out = combine(&vec![2i64; 50], &epochs(&[(0, 3), (4, 7), (2, 40)])).unwrap();
        assert!(out[..3].iter().all(|&s| s == 2), "unscored epochs keep Nora's stage");
        assert!(out[3..10].iter().all(|&s| s == 4));
        assert!(out[10..].iter().all(|&s| s == 2));
    }

    #[test]
    fn no_sleep_or_no_data_keeps_the_estimate() {
        assert_eq!(combine(&[2; 30], &epochs(&[(4, 30)])), None);
        let night = NightSignals {
            start_ds: 0, end_ds: 9_000, start_unix_s: 1.76e9, beats: &[], motion: &[], temperature: &[],
        };
        let mut cache = Cache::open(&std::env::temp_dir().join("nora-no-such-night.sqlite"));
        assert_eq!(improve(&[2; 30], &night, &mut cache), None);
    }

    #[test]
    fn a_remembered_night_survives_a_restart_and_unused_ones_are_dropped() {
        let db = std::env::temp_dir().join(format!("nora-stages-{}.sqlite", std::process::id()));
        let model = epochs(&[(4, 2), (1, 3), (0, 1), (3, 2)]);
        let mut first = Cache::open(&db);
        first.put("a".into(), &model);
        first.put("b".into(), &model);
        first.save();
        let mut second = Cache::open(&db);
        assert_eq!(second.get("a"), Some(model));
        assert_eq!(second.get("missing"), None);
        second.save();
        assert_eq!(Cache::open(&db).get("b"), None);
        let _ = std::fs::remove_file(db.with_extension("stages.json"));
    }
}
