//! wav2sleep (Carter & Tarassenko, 2024, MIT): a sleep stager trained on more than 10,000
//! laboratory nights, run here in plain Rust on heartbeat times alone.
//!
//! The published model reads heart waveforms. The ring sends beat times instead, so each
//! beat is drawn as a standard ECG complex and as a standard pulse wave, the model scores
//! both, and the two results are averaged.
//!
//! `data/wav2sleep_f16.bin` holds the released weights of the ECG and PPG encoders and the
//! shared layers as little-endian half floats, in the order [`Net::load`] reads them.

use std::sync::OnceLock;

/// Samples per 30 s epoch.
const EPOCH: usize = 1024;
const DIM: usize = 128;
const HEADS: usize = 8;
const FF: usize = 512;
/// Channels after each halving block of an encoder.
const CHANNELS: [usize; 8] = [16, 16, 32, 32, 64, 64, 128, 128];
const DILATIONS: [usize; 5] = [1, 2, 4, 8, 16];
/// Longer nights than this are left to the other methods.
const MAX_EPOCHS: usize = 14 * 120;

/// Probabilities of wake, light, deep and REM for one epoch.
pub(crate) type Probabilities = [f32; 4];

static WEIGHTS: &[u8] = include_bytes!("../data/wav2sleep_f16.bin");
static NET: OnceLock<Net> = OnceLock::new();

/// Scores `epochs` epochs of 30 s from beat times in seconds since the first epoch.
pub(crate) fn stage(beats: &[f64], epochs: usize) -> Option<Vec<Probabilities>> {
    if epochs == 0 || epochs > MAX_EPOCHS || beats.len() < 2 {
        return None;
    }
    let net = NET.get_or_init(Net::load);
    let (ecg, pulse) = std::thread::scope(|scope| {
        let ecg = scope.spawn(|| net.run(&net.ecg, draw(beats, epochs, Shape::Ecg)));
        let pulse = net.run(&net.pulse, draw(beats, epochs, Shape::Pulse));
        ecg.join().ok().map(|ecg| (ecg, pulse))
    })?;
    let mean = ecg.iter().zip(&pulse).map(|(a, b)| std::array::from_fn(|i| (a[i] + b[i]) / 2.0));
    Some(mean.collect())
}

// ?? drawing the beats ????????????????????????????????????????????????????????

#[derive(Clone, Copy)]
enum Shape {
    Ecg,
    Pulse,
}

/// One standard wave per beat, scaled to zero mean and unit variance over the night.
fn draw(beats: &[f64], epochs: usize, shape: Shape) -> Vec<f32> {
    let rate = EPOCH as f64 / 30.0;
    // Offset from the beat (s), height, width (s).
    let waves: &[(f64, f64, f64)] = match shape {
        Shape::Ecg => &[(0.0, 1.0, 0.012), (-0.16, 0.12, 0.022), (0.26, 0.25, 0.045)],
        Shape::Pulse => &[(0.18, 1.0, 0.07), (0.42, 0.35, 0.09)],
    };
    let mut out = vec![0f64; epochs * EPOCH];
    for (i, &beat) in beats.iter().enumerate() {
        let interval = beats.get(i + 1).map_or(0.9, |next| next - beat).clamp(0.3, 2.0);
        for &(offset, height, width) in waves {
            let stretch = match shape {
                Shape::Ecg => 1.0,
                Shape::Pulse => (interval / 0.9).sqrt(),
            };
            let centre = beat + offset * stretch;
            // Sample `k` is taken at (k + 1) / rate.
            let middle = (centre * rate).round_ties_even() as i64 - 1;
            for k in middle - 14..=middle + 14 {
                if let Some(cell) = usize::try_from(k).ok().and_then(|k| out.get_mut(k)) {
                    let z = ((k + 1) as f64 / rate - centre) / width;
                    *cell += height * (-0.5 * z * z).exp();
                }
            }
        }
    }
    let n = out.len() as f64;
    let mean = out.iter().sum::<f64>() / n;
    let deviation = (out.iter().map(|x| (x - mean).powi(2)).sum::<f64>() / (n - 1.0)).sqrt() + 1e-6;
    out.into_iter().map(|x| ((x - mean) / deviation) as f32).collect()
}

// ?? the network ??????????????????????????????????????????????????????????????

struct Encoder {
    /// Per block: three convolutions of width 3 and the 1-wide shortcut.
    blocks: Vec<[Vec<f32>; 4]>,
    weight: Vec<f32>,
    bias: Vec<f32>,
}

struct Attention {
    norm1: [Vec<f32>; 2],
    project: Vec<f32>,
    project_bias: Vec<f32>,
    out: Vec<f32>,
    out_bias: Vec<f32>,
    norm2: [Vec<f32>; 2],
    up: Vec<f32>,
    up_bias: Vec<f32>,
    down: Vec<f32>,
    down_bias: Vec<f32>,
}

struct Net {
    ecg: Encoder,
    pulse: Encoder,
    token: Vec<f32>,
    layers: Vec<Attention>,
    /// Per dilated convolution: weights, norm scale, norm shift.
    sequence: Vec<[Vec<f32>; 3]>,
    classifier: Vec<f32>,
    classifier_bias: Vec<f32>,
}

/// `channels` rows of `len` samples, one after the other.
struct Rows {
    data: Vec<f32>,
    len: usize,
}

impl Net {
    fn load() -> Net {
        let mut at = 0;
        let mut take = |n: usize| -> Vec<f32> {
            let bytes = &WEIGHTS[at * 2..(at + n) * 2];
            at += n;
            bytes.chunks_exact(2).map(|b| half(u16::from_le_bytes([b[0], b[1]]))).collect()
        };
        let encoder = |take: &mut dyn FnMut(usize) -> Vec<f32>| {
            let mut input = 1;
            let blocks = CHANNELS
                .iter()
                .map(|&c| {
                    let block = [take(c * input * 3), take(c * c * 3), take(c * c * 3), take(c * input)];
                    input = c;
                    block
                })
                .collect();
            Encoder { blocks, weight: take(DIM * DIM * 4), bias: take(DIM) }
        };
        let ecg = encoder(&mut take);
        let pulse = encoder(&mut take);
        let token = take(DIM);
        let layers = (0..2)
            .map(|_| Attention {
                norm1: [take(DIM), take(DIM)],
                project: take(3 * DIM * DIM),
                project_bias: take(3 * DIM),
                out: take(DIM * DIM),
                out_bias: take(DIM),
                norm2: [take(DIM), take(DIM)],
                up: take(FF * DIM),
                up_bias: take(FF),
                down: take(DIM * FF),
                down_bias: take(DIM),
            })
            .collect();
        let sequence = (0..2 * DILATIONS.len()).map(|_| [take(DIM * DIM * 5), take(DIM), take(DIM)]).collect();
        let net = Net { ecg, pulse, token, layers, sequence, classifier: take(4 * DIM), classifier_bias: take(4) };
        assert_eq!(at * 2, WEIGHTS.len(), "weight file length");
        net
    }

    fn run(&self, encoder: &Encoder, signal: Vec<f32>) -> Vec<Probabilities> {
        let epochs = signal.len() / EPOCH;
        let features = encoder.run(signal);
        // Epoch features as rows of channels, the layout of the convolutions.
        let mut x = Rows { data: vec![0.0; DIM * epochs], len: epochs };
        for e in 0..epochs {
            let mut tokens = [self.token.clone(), features[e * DIM..(e + 1) * DIM].to_vec()];
            for layer in &self.layers {
                layer.run(&mut tokens);
            }
            for c in 0..DIM {
                x.data[c * epochs + e] = tokens[0][c];
            }
        }
        for block in self.sequence.chunks_exact(DILATIONS.len()) {
            let mut y = Rows { data: x.data.clone(), len: epochs };
            for ([weight, scale, shift], &dilation) in block.iter().zip(&DILATIONS) {
                y = convolve(&y, weight, 5, 1, dilation);
                channel_norm(&mut y, scale, shift);
                gelu(&mut y.data);
            }
            for (a, b) in x.data.iter_mut().zip(&y.data) {
                *a += b;
            }
            gelu(&mut x.data);
        }
        (0..epochs)
            .map(|e| {
                let logits: [f32; 4] = std::array::from_fn(|k| {
                    let row = &self.classifier[k * DIM..(k + 1) * DIM];
                    self.classifier_bias[k] + row.iter().enumerate().map(|(c, w)| w * x.data[c * epochs + e]).sum::<f32>()
                });
                softmax(logits)
            })
            .collect()
    }
}

impl Encoder {
    /// `DIM` features per epoch.
    fn run(&self, signal: Vec<f32>) -> Vec<f32> {
        let mut x = Rows { len: signal.len(), data: signal };
        for [first, second, third, shortcut] in &self.blocks {
            let mut y = convolve(&x, first, 3, 1, 1);
            for (weight, stride) in [(second, 1), (third, 2)] {
                instance_norm(&mut y);
                gelu(&mut y.data);
                y = convolve(&y, weight, 3, stride, 1);
            }
            instance_norm(&mut y);
            gelu(&mut y.data);
            let skip = convolve(&x, shortcut, 1, 2, 1);
            for (a, b) in y.data.iter_mut().zip(&skip.data) {
                *a += b;
            }
            gelu(&mut y.data);
            x = y;
        }
        // Four steps of 128 channels are left per epoch.
        let epochs = x.len / 4;
        let mut out = vec![0.0; epochs * DIM];
        let mut flat = [0f32; DIM * 4];
        for (e, out) in out.chunks_exact_mut(DIM).enumerate() {
            for step in 0..4 {
                for c in 0..DIM {
                    flat[step * DIM + c] = x.data[c * x.len + e * 4 + step];
                }
            }
            linear(&self.weight, &self.bias, &flat, out);
            gelu(out);
        }
        out
    }
}

impl Attention {
    /// One pre-norm transformer layer over the summary token and the signal's token.
    fn run(&self, tokens: &mut [Vec<f32>; 2]) {
        let size = DIM / HEADS;
        let projected = [0, 1].map(|t| {
            let x = layer_norm(&tokens[t], &self.norm1);
            let mut out = vec![0.0; 3 * DIM];
            linear(&self.project, &self.project_bias, &x, &mut out);
            out
        });
        let mut mixed = [vec![0.0; DIM], vec![0.0; DIM]];
        for (t, mixed) in mixed.iter_mut().enumerate() {
            for h in 0..HEADS {
                let part = |token: usize, kind: usize| &projected[token][kind * DIM + h * size..kind * DIM + (h + 1) * size];
                let score = [0, 1].map(|o| dot(part(t, 0), part(o, 1)) / (size as f32).sqrt());
                let top = score[0].max(score[1]);
                let raw = score.map(|s| (s - top).exp());
                for o in 0..2 {
                    let share = raw[o] / (raw[0] + raw[1]);
                    for (m, v) in mixed[h * size..(h + 1) * size].iter_mut().zip(part(o, 2)) {
                        *m += share * v;
                    }
                }
            }
        }
        for (token, mixed) in tokens.iter_mut().zip(&mixed) {
            let mut out = vec![0.0; DIM];
            linear(&self.out, &self.out_bias, mixed, &mut out);
            token.iter_mut().zip(&out).for_each(|(a, b)| *a += b);
            let x = layer_norm(token, &self.norm2);
            let mut wide = vec![0.0; FF];
            linear(&self.up, &self.up_bias, &x, &mut wide);
            gelu(&mut wide);
            linear(&self.down, &self.down_bias, &wide, &mut out);
            token.iter_mut().zip(&out).for_each(|(a, b)| *a += b);
        }
    }
}

// ?? arithmetic ???????????????????????????????????????????????????????????????

/// IEEE half to single precision. The weights hold no infinities.
fn half(bits: u16) -> f32 {
    let sign = if bits & 0x8000 != 0 { -1.0 } else { 1.0 };
    let exponent = i32::from(bits >> 10 & 0x1f);
    let fraction = f32::from(bits & 0x3ff) / 1024.0;
    sign * if exponent == 0 { fraction * 2f32.powi(-14) } else { (1.0 + fraction) * 2f32.powi(exponent - 15) }
}

/// Convolution with "same" padding. `weight` is `[out][in][width]`.
fn convolve(x: &Rows, weight: &[f32], width: usize, stride: usize, dilation: usize) -> Rows {
    /// Output samples per pass: small enough for the rows of a pass to stay in cache.
    const PASS: usize = 1024;
    let inputs = x.data.len() / x.len;
    let taps = inputs * width;
    let len = x.len.div_ceil(stride);
    // Zeros around each row, and for stride 2 the even samples apart from the odd ones, so
    // that every tap reads one unbroken run of samples.
    let reach = width / 2 * dilation;
    let phase = (x.len + 2 * reach).div_ceil(stride) + 1;
    let mut padded = vec![0f32; inputs * stride * phase];
    for (row, out) in x.data.chunks_exact(x.len).zip(padded.chunks_exact_mut(stride * phase)) {
        for (t, v) in row.iter().enumerate() {
            let at = t + reach;
            out[at % stride * phase + at / stride] = *v;
        }
    }
    let sources: Vec<&[f32]> = (0..taps)
        .map(|tap| {
            let (i, shift) = (tap / width, tap % width * dilation);
            let start = (i * stride + shift % stride) * phase + shift / stride;
            &padded[start..start + len]
        })
        .collect();
    let mut out = vec![0f32; weight.len() / taps * len];
    for from in (0..len).step_by(PASS) {
        let to = (from + PASS).min(len);
        for (row, weights) in out.chunks_exact_mut(len).zip(weight.chunks_exact(taps)) {
            let row = &mut row[from..to];
            for (source, w) in sources.chunks(4).zip(weights.chunks(4)) {
                if let ([a, b, c, d], [wa, wb, wc, wd]) = (source, w) {
                    let (a, b, c, d) = (&a[from..to], &b[from..to], &c[from..to], &d[from..to]);
                    for (t, y) in row.iter_mut().enumerate() {
                        *y += wa * a[t] + wb * b[t] + wc * c[t] + wd * d[t];
                    }
                } else {
                    for (a, w) in source.iter().zip(w) {
                        row.iter_mut().zip(&a[from..to]).for_each(|(y, a)| *y += w * a);
                    }
                }
            }
        }
    }
    Rows { data: out, len }
}

/// Zero mean and unit variance per channel over the whole night.
fn instance_norm(x: &mut Rows) {
    for row in x.data.chunks_exact_mut(x.len) {
        let n = row.len() as f64;
        let mean = row.iter().map(|&v| f64::from(v)).sum::<f64>() / n;
        let variance = row.iter().map(|&v| (f64::from(v) - mean).powi(2)).sum::<f64>() / n;
        let (mean, scale) = (mean as f32, (1.0 / (variance + 1e-2).sqrt()) as f32);
        row.iter_mut().for_each(|v| *v = (*v - mean) * scale);
    }
}

/// Layer norm over the channels of each step.
fn channel_norm(x: &mut Rows, scale: &[f32], shift: &[f32]) {
    let channels = scale.len();
    for t in 0..x.len {
        let mean = (0..channels).map(|c| x.data[c * x.len + t]).sum::<f32>() / channels as f32;
        let variance = (0..channels).map(|c| (x.data[c * x.len + t] - mean).powi(2)).sum::<f32>() / channels as f32;
        let k = 1.0 / (variance + 1e-5).sqrt();
        for c in 0..channels {
            let v = &mut x.data[c * x.len + t];
            *v = (*v - mean) * k * scale[c] + shift[c];
        }
    }
}

fn layer_norm(x: &[f32], [scale, shift]: &[Vec<f32>; 2]) -> Vec<f32> {
    let n = x.len() as f32;
    let mean = x.iter().sum::<f32>() / n;
    let k = 1.0 / (x.iter().map(|v| (v - mean).powi(2)).sum::<f32>() / n + 1e-5).sqrt();
    x.iter().zip(scale.iter().zip(shift)).map(|(v, (a, b))| (v - mean) * k * a + b).collect()
}

fn dot(a: &[f32], b: &[f32]) -> f32 {
    a.iter().zip(b).map(|(x, y)| x * y).sum()
}

fn linear(weight: &[f32], bias: &[f32], x: &[f32], out: &mut [f32]) {
    for ((o, row), b) in out.iter_mut().zip(weight.chunks_exact(x.len())).zip(bias) {
        *o = b + dot(row, x);
    }
}

fn softmax(x: [f32; 4]) -> Probabilities {
    let top = x.iter().copied().fold(f32::MIN, f32::max);
    let e = x.map(|v| (v - top).exp());
    let sum: f32 = e.iter().sum();
    e.map(|v| v / sum)
}

const GELU_REACH: f32 = 8.0;
const GELU_STEPS: f32 = 512.0;

/// `x * Phi(x)` read from a table: the exact function would take most of the running time.
/// The error of the interpolation is below 1e-6.
fn gelu(x: &mut [f32]) {
    static TABLE: OnceLock<Vec<f32>> = OnceLock::new();
    let table = TABLE.get_or_init(|| {
        (0..=(2.0 * GELU_REACH * GELU_STEPS) as usize + 1)
            .map(|i| {
                let v = i as f64 / f64::from(GELU_STEPS) - f64::from(GELU_REACH);
                (v * 0.5 * erfc(-v / std::f64::consts::SQRT_2)) as f32
            })
            .collect()
    });
    for v in x {
        *v = if *v >= GELU_REACH {
            *v
        } else if *v <= -GELU_REACH {
            0.0
        } else {
            let at = (*v + GELU_REACH) * GELU_STEPS;
            let i = at as usize;
            let (a, b) = (table[i], table[i + 1]);
            a + (b - a) * (at - i as f32)
        };
    }
}

/// Complementary error function (Numerical Recipes, relative error below 1.2e-7).
fn erfc(x: f64) -> f64 {
    let t = 1.0 / (1.0 + 0.5 * x.abs());
    let c = [
        -1.26551223, 1.00002368, 0.37409196, 0.09678418, -0.18628806, 0.27886807, -1.13520398, 1.48851587, -0.82215223,
        0.17087277,
    ];
    let y = t * (-x * x + c.iter().rev().fold(0.0, |sum, c| sum * t + c)).exp();
    if x >= 0.0 { y } else { 2.0 - y }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn convolution_matches_the_definition() {
        let x = Rows { data: (0..26).map(|i| (i * 7 % 11) as f32 - 5.0).collect(), len: 13 };
        for (width, stride, dilation) in [(3, 1, 1), (3, 2, 1), (1, 2, 1), (5, 1, 4)] {
            let weight: Vec<f32> = (0..3 * 2 * width).map(|i| (i * 5 % 7) as f32 / 3.0 - 1.0).collect();
            let y = convolve(&x, &weight, width, stride, dilation);
            for o in 0..3 {
                for t in 0..y.len {
                    let mut sum = 0.0;
                    for i in 0..2 {
                        for k in 0..width {
                            let at = (t * stride + k * dilation) as i64 - (width / 2 * dilation) as i64;
                            if (0..13).contains(&at) {
                                sum += weight[(o * 2 + i) * width + k] * x.data[i * 13 + at as usize];
                            }
                        }
                    }
                    assert!((y.data[o * y.len + t] - sum).abs() < 1e-4, "{width} {stride} {dilation}: {o} {t}");
                }
            }
        }
    }

    #[test]
    fn half_floats_and_gelu() {
        assert_eq!([0x3c00, 0xc000, 0x3555, 0x0001].map(half), [1.0, -2.0, 0.333_251_95, 5.960_464_5e-8]);
        let mut x = [-9.0, -1.0, 0.0, 1.0, 9.0];
        gelu(&mut x);
        for (a, b) in x.iter().zip([0.0, -0.158_655_25, 0.0, 0.841_344_75, 9.0]) {
            assert!((a - b).abs() < 2e-6, "{a} {b}");
        }
    }

    /// Fixed beats against the output of the released PyTorch model.
    #[test]
    fn agrees_with_the_released_model() {
        let mut beats = vec![0.5];
        while beats[beats.len() - 1] < 1_800.0 {
            let t: f64 = beats[beats.len() - 1];
            beats.push(t + 0.95 + 0.06 * (t / 3.1).sin() + 0.08 * (t / 240.0).sin());
        }
        let p = stage(&beats, 60).unwrap();
        for (epoch, expected) in EXPECTED {
            for (a, b) in p[epoch].iter().zip(expected) {
                assert!((a - b).abs() < 5e-3, "epoch {epoch}: {:?} {expected:?}", p[epoch]);
            }
        }
    }

    const EXPECTED: [(usize, Probabilities); 4] = [(2, [0.7866, 0.1916, 0.0212, 0.0006]), (20, [0.4885, 0.3137, 0.1726, 0.0252]), (40, [0.8762, 0.0482, 0.0102, 0.0654]), (58, [0.3950, 0.4938, 0.0450, 0.0662])];

    #[test]
    fn too_little_or_too_much_is_refused() {
        assert!(stage(&[1.0], 10).is_none());
        assert!(stage(&[1.0, 2.0], 0).is_none());
        assert!(stage(&[1.0, 2.0], MAX_EPOCHS + 1).is_none());
    }
}
