use nnnoiseless::DenoiseState;
use serde::{Deserialize, Serialize};
use std::collections::VecDeque;

/// Half of an Opus 20 ms frame at 48 kHz (960 / 2 = 480 samples = 10 ms).
pub const RNNOISE_FRAME: usize = DenoiseState::FRAME_SIZE;
pub const OPUS_FRAME: usize = 960;
/// 4 × 10 ms lookahead chunks (40 ms) to block isolated trackpad clicks without clipping speech onset.
const LOOKAHEAD_CHUNKS: usize = 4;
/// Consecutive 10 ms speech-like chunks required to open the transient blocker (~30 ms).
const ONSET_CHUNKS_REQUIRED: u8 = 3;
/// Hang time after speech drops (~400 ms) so consonants and short pauses never chop.
const SPEECH_HOLD_CHUNKS: u8 = 40;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Deserialize, Serialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum ActivationMode {
    #[default]
    PushToTalk,
    Continuous,
    Vad,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct DspConfig {
    #[serde(default)]
    pub activation_mode: ActivationMode,
    #[serde(default = "default_true")]
    pub vad_auto: bool,
    /// Threshold on TS3's -50..+50 meter scale.
    #[serde(default = "default_vad_threshold")]
    pub vad_threshold: f32,
    #[serde(default)]
    pub add_vad_to_ptt: bool,
    #[serde(default = "default_release_delay_ms")]
    pub release_delay_ms: u32,
    #[serde(default = "default_true")]
    pub typing_attenuation: bool,
    #[serde(default = "default_true")]
    pub trackpad_suppression: bool,
    #[serde(default = "default_true")]
    pub echo_cancellation: bool,
    #[serde(default = "default_true")]
    pub noise_suppression: bool,
    /// 0.0 (bypass) .. 1.0 (full RNNoise suppression + non-speech floor attenuation)
    #[serde(default = "default_ns_strength")]
    pub noise_suppression_strength: f32,
    #[serde(default = "default_true")]
    pub echo_reduction: bool,
    /// Playback ducking attenuation in dB while transmitting (default 10 dB).
    #[serde(default = "default_ducking_db")]
    pub ducking_db: f32,
}

fn default_true() -> bool {
    true
}
fn default_vad_threshold() -> f32 {
    -15.0
}
fn default_release_delay_ms() -> u32 {
    300
}
fn default_ns_strength() -> f32 {
    1.0
}
fn default_ducking_db() -> f32 {
    10.0
}

impl Default for DspConfig {
    fn default() -> Self {
        Self {
            activation_mode: ActivationMode::PushToTalk,
            vad_auto: true,
            vad_threshold: default_vad_threshold(),
            add_vad_to_ptt: false,
            release_delay_ms: default_release_delay_ms(),
            typing_attenuation: true,
            trackpad_suppression: true,
            echo_cancellation: true,
            noise_suppression: true,
            noise_suppression_strength: default_ns_strength(),
            echo_reduction: true,
            ducking_db: default_ducking_db(),
        }
    }
}

pub struct FrameMetrics {
    /// TS3-style level meter value in [-50.0, 50.0].
    pub meter_db: f32,
    /// RNNoise neural VAD probability in [0.0, 1.0].
    pub vad_prob: f32,
    /// Whether VAD considers this frame to contain speech (including release hold).
    pub voice_active: bool,
}

/// 2-pole Butterworth high-pass biquad filter (12 dB/oct @ 120 Hz, 48 kHz)
/// to strongly reject structure-borne MacBook Taptic Engine trackpad thumps and desk bumps.
struct BiquadHp {
    b0: f32,
    b1: f32,
    b2: f32,
    a1: f32,
    a2: f32,
    x1: f32,
    x2: f32,
    y1: f32,
    y2: f32,
}

impl BiquadHp {
    fn new(cutoff_hz: f32, sample_rate: f32) -> Self {
        let w0 = std::f32::consts::TAU * cutoff_hz / sample_rate;
        let cos_w0 = w0.cos();
        let sin_w0 = w0.sin();
        let q = std::f32::consts::FRAC_1_SQRT_2;
        let alpha = sin_w0 / (2.0 * q);
        let a0 = 1.0 + alpha;
        Self {
            b0: ((1.0 + cos_w0) * 0.5) / a0,
            b1: (-(1.0 + cos_w0)) / a0,
            b2: ((1.0 + cos_w0) * 0.5) / a0,
            a1: (-2.0 * cos_w0) / a0,
            a2: (1.0 - alpha) / a0,
            x1: 0.0,
            x2: 0.0,
            y1: 0.0,
            y2: 0.0,
        }
    }

    fn reset(&mut self) {
        self.x1 = 0.0;
        self.x2 = 0.0;
        self.y1 = 0.0;
        self.y2 = 0.0;
    }

    #[inline]
    fn process(&mut self, x: f32) -> f32 {
        let y = self.b0 * x + self.b1 * self.x1 + self.b2 * self.x2
            - self.a1 * self.y1
            - self.a2 * self.y2;
        self.x2 = self.x1;
        self.x1 = x;
        self.y2 = self.y1;
        self.y1 = y;
        y.clamp(-1.0, 1.0)
    }
}

pub struct DspPipeline {
    denoiser: Box<DenoiseState<'static>>,
    rn_in: [f32; RNNOISE_FRAME],
    rn_out: [f32; RNNOISE_FRAME],
    /// 1-frame (10 ms) delay line so dry audio aligns cleanly with RNNoise synthesis output.
    dry_delay: [f32; RNNOISE_FRAME],
    /// 40 ms lookahead ring buffer for sustained-speech gating (blocks trackpad/key clicks).
    lookahead: VecDeque<[f32; RNNOISE_FRAME]>,
    hp_filter: BiquadHp,
    lp_detect: f32,
    env_slow: f32,
    typing_gain: f32,
    floor_gain: f32,
    onset_chunks: u8,
    speech_hold_chunks: u8,
    gate_gain: f32,
    hold_frames: u32,
    smoothed_db: f32,
    warmed_up: bool,
}

impl DspPipeline {
    pub fn new() -> Self {
        Self {
            denoiser: DenoiseState::new(),
            rn_in: [0.0; RNNOISE_FRAME],
            rn_out: [0.0; RNNOISE_FRAME],
            dry_delay: [0.0; RNNOISE_FRAME],
            lookahead: VecDeque::with_capacity(LOOKAHEAD_CHUNKS + 1),
            hp_filter: BiquadHp::new(120.0, 48000.0),
            lp_detect: 0.0,
            env_slow: 0.002,
            typing_gain: 1.0,
            floor_gain: 1.0,
            onset_chunks: 0,
            speech_hold_chunks: 0,
            gate_gain: 0.03,
            hold_frames: 0,
            smoothed_db: -50.0,
            warmed_up: false,
        }
    }

    pub fn reset(&mut self) {
        self.hp_filter.reset();
        self.lp_detect = 0.0;
        self.dry_delay.fill(0.0);
        self.lookahead.clear();
        self.env_slow = 0.002;
        self.typing_gain = 1.0;
        self.floor_gain = 1.0;
        self.onset_chunks = 0;
        self.speech_hold_chunks = 0;
        self.gate_gain = 0.03;
        self.hold_frames = 0;
        self.smoothed_db = -50.0;
        self.warmed_up = false;
    }

    /// Processes a single 20 ms / 960-sample 48 kHz mono frame in place.
    /// `apply_echo_gate` should be false during local mic loopback tests.
    pub fn process_frame(
        &mut self,
        samples: &mut [f32],
        cfg: &DspConfig,
        output_rms: f32,
        apply_echo_gate: bool,
    ) -> FrameMetrics {
        // 1. 2-pole 120 Hz Butterworth high-pass filter (12 dB/oct) for trackpad & desk rumble.
        if cfg.trackpad_suppression {
            for s in samples.iter_mut() {
                *s = self.hp_filter.process(*s);
            }
        }

        // 2. RNNoise + time-aligned blend + sustained-speech transient gate.
        let strength = if cfg.noise_suppression {
            cfg.noise_suppression_strength.clamp(0.0, 1.0)
        } else {
            0.0
        };
        let use_transient_gate = cfg.typing_attenuation || cfg.trackpad_suppression;

        let mut vad_max = 0.0f32;
        for chunk in samples.chunks_exact_mut(RNNOISE_FRAME) {
            // Measure chunk energy, crest, and low-band (<320 Hz) ratio.
            let mut sum_sq = 0.0f32;
            let mut low_sq = 0.0f32;
            let mut peak = 0.0f32;
            const LP_ALPHA: f32 = 0.041;
            for &s in chunk.iter() {
                sum_sq += s * s;
                let a = s.abs();
                if a > peak {
                    peak = a;
                }
                self.lp_detect += LP_ALPHA * (s - self.lp_detect);
                low_sq += self.lp_detect * self.lp_detect;
            }
            let chunk_rms = (sum_sq / RNNOISE_FRAME as f32).sqrt();
            let crest = if chunk_rms > 1e-4 { peak / chunk_rms } else { 1.0 };
            let low_ratio = if sum_sq > 1e-8 {
                (low_sq / sum_sq).clamp(0.0, 1.0)
            } else {
                0.0
            };

            let is_click_like = (cfg.typing_attenuation
                && crest > 4.8
                && chunk_rms > self.env_slow * 2.2
                && chunk_rms > 0.01)
                || (cfg.trackpad_suppression
                    && low_ratio > 0.40
                    && chunk_rms > self.env_slow * 2.0
                    && chunk_rms > 0.008);

            for (dst, src) in self.rn_in.iter_mut().zip(chunk.iter()) {
                *dst = (*src * 32767.0).clamp(-32768.0, 32767.0);
            }
            let prob = self.denoiser.process_frame(&mut self.rn_out, &self.rn_in);
            if prob > vad_max {
                vad_max = prob;
            }

            let mut processed = [0.0f32; RNNOISE_FRAME];
            if !self.warmed_up {
                self.dry_delay.copy_from_slice(chunk);
                self.warmed_up = true;
                if strength <= 0.001 {
                    processed.copy_from_slice(chunk);
                }
            } else if strength > 0.001 {
                let target_floor = if prob >= 0.38 {
                    1.0
                } else {
                    let min_gain = 1.0 - 0.88 * strength;
                    let t = (prob / 0.38).clamp(0.0, 1.0);
                    min_gain + (1.0 - min_gain) * t * t
                };
                let floor_rate = if target_floor > self.floor_gain {
                    0.50
                } else {
                    0.08
                };
                self.floor_gain += (target_floor - self.floor_gain) * floor_rate;

                let dry = 1.0 - strength;
                for i in 0..RNNOISE_FRAME {
                    let clean = (self.rn_out[i] / 32767.0).clamp(-1.0, 1.0);
                    let aligned_dry = self.dry_delay[i];
                    self.dry_delay[i] = chunk[i];
                    let mixed = aligned_dry * dry + clean * strength;
                    processed[i] = (mixed * self.floor_gain).clamp(-1.0, 1.0);
                }
            } else {
                self.floor_gain = 1.0;
                self.dry_delay.copy_from_slice(chunk);
                processed.copy_from_slice(chunk);
            }

            // Sustained-speech detector: trackpad press/release & key taps never stay voiced for >=30 ms.
            let is_speech_chunk =
                prob >= 0.36 && chunk_rms > 0.0025 && (!is_click_like || self.speech_hold_chunks > 0);
            if is_speech_chunk {
                self.onset_chunks = self.onset_chunks.saturating_add(1).min(20);
                if self.onset_chunks >= ONSET_CHUNKS_REQUIRED {
                    self.speech_hold_chunks = SPEECH_HOLD_CHUNKS;
                } else if self.speech_hold_chunks > 0 {
                    self.speech_hold_chunks = SPEECH_HOLD_CHUNKS;
                }
            } else {
                // Fast reset on silence/non-speech so press + release trackpad clicks don't sum together.
                self.onset_chunks = self.onset_chunks.saturating_sub(2);
                self.speech_hold_chunks = self.speech_hold_chunks.saturating_sub(1);
                if !is_click_like {
                    self.env_slow = self.env_slow * 0.94 + chunk_rms * 0.06;
                }
            }

            if use_transient_gate {
                // Hold short 40 ms lookahead ring so confirmed speech opens cleanly with full attack.
                self.lookahead.push_back(processed);
                let out_chunk = if self.lookahead.len() > LOOKAHEAD_CHUNKS {
                    self.lookahead.pop_front().unwrap_or([0.0; RNNOISE_FRAME])
                } else {
                    [0.0; RNNOISE_FRAME]
                };

                // Extra attenuation on click-like non-speech frames even if lookahead releases them.
                if is_click_like && self.speech_hold_chunks == 0 {
                    self.typing_gain += (0.04 - self.typing_gain) * 0.9;
                } else {
                    self.typing_gain += (1.0 - self.typing_gain) * 0.25;
                }

                // Smooth gate target: completely suppress isolated trackpad/keyboard bursts during idle.
                let target_gate = if self.speech_hold_chunks > 0 {
                    1.0
                } else {
                    0.025 // ≈ -32 dB
                };
                let gate_rate = if target_gate > self.gate_gain {
                    0.45
                } else {
                    0.18
                };
                self.gate_gain += (target_gate - self.gate_gain) * gate_rate;

                let combined = self.gate_gain * self.typing_gain;
                for (dst, src) in chunk.iter_mut().zip(out_chunk.iter()) {
                    *dst = (*src * combined).clamp(-1.0, 1.0);
                }
            } else {
                chunk.copy_from_slice(&processed);
            }
        }

        // 3. Lightweight acoustic echo gate (disabled during local loopback mic test).
        if apply_echo_gate && cfg.echo_cancellation && output_rms > 0.03 {
            let mut sum_sq = 0.0f32;
            for &s in samples.iter() {
                sum_sq += s * s;
            }
            let mic_rms = (sum_sq / samples.len().max(1) as f32).sqrt();
            if mic_rms < output_rms * 0.35 && vad_max < 0.75 {
                for s in samples.iter_mut() {
                    *s *= 0.25;
                }
            }
        }

        // 4. Compute RMS dB mapped onto TS3's -50 .. +50 scale.
        let mut energy = 0.0f32;
        for &s in samples.iter() {
            energy += s * s;
        }
        let rms = (energy / samples.len().max(1) as f32).sqrt();
        let dbfs = if rms > 1e-6 {
            20.0 * rms.log10()
        } else {
            -100.0
        };
        let raw_meter = ((dbfs + 65.0) * (100.0 / 65.0) - 50.0).clamp(-50.0, 50.0);
        if raw_meter > self.smoothed_db {
            self.smoothed_db = self.smoothed_db * 0.3 + raw_meter * 0.7;
        } else {
            self.smoothed_db = self.smoothed_db * 0.78 + raw_meter * 0.22;
        }

        // 5. Voice Activity Detection with release hold.
        let instant_active = if cfg.vad_auto {
            self.speech_hold_chunks > 0 || (vad_max >= 0.36 && dbfs > -56.0 && !use_transient_gate)
        } else {
            raw_meter >= cfg.vad_threshold
        };

        let release_frames = (cfg.release_delay_ms / 20).max(2);
        if instant_active {
            self.hold_frames = release_frames;
        } else if self.hold_frames > 0 {
            self.hold_frames -= 1;
        }

        FrameMetrics {
            meter_db: self.smoothed_db,
            vad_prob: vad_max,
            voice_active: self.hold_frames > 0,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dsp_silence_stays_low_and_finite() {
        let mut dsp = DspPipeline::new();
        let cfg = DspConfig::default();
        let mut frame = vec![0.0f32; OPUS_FRAME];
        let metrics = dsp.process_frame(&mut frame, &cfg, 0.0, true);
        assert!(metrics.meter_db <= -45.0);
        assert!(!metrics.voice_active);
        assert!(frame.iter().all(|s| s.is_finite()));
    }

    #[test]
    fn dsp_attenuates_steady_broadband_noise_strongly() {
        let mut dsp = DspPipeline::new();
        let cfg_on = DspConfig {
            noise_suppression: true,
            noise_suppression_strength: 1.0,
            typing_attenuation: false,
            echo_cancellation: false,
            ..Default::default()
        };
        let mut state: u32 = 0x1234_5678;
        let mut next_noise = || {
            state = state.wrapping_mul(1664525).wrapping_add(1013904223);
            ((state >> 8) as f32 / (1u32 << 24) as f32 * 2.0 - 1.0) * 0.08
        };
        let mut in_energy = 0.0f64;
        let mut out_energy = 0.0f64;
        for idx in 0..80 {
            let mut frame: Vec<f32> = (0..OPUS_FRAME).map(|_| next_noise()).collect();
            let frame_in: f64 = frame.iter().map(|s| (*s as f64) * (*s as f64)).sum();
            dsp.process_frame(&mut frame, &cfg_on, 0.0, false);
            assert!(frame.iter().all(|s| s.is_finite() && s.abs() <= 1.0));
            if idx >= 40 {
                in_energy += frame_in;
                out_energy += frame.iter().map(|s| (*s as f64) * (*s as f64)).sum::<f64>();
            }
        }
        let reduction_db = 10.0 * (in_energy / out_energy.max(1e-12)).log10();
        assert!(
            reduction_db > 18.0,
            "Expected >18 dB noise reduction, got {reduction_db:.1} dB"
        );
    }

    #[test]
    fn dsp_suppresses_macbook_trackpad_press_and_release() {
        let mut dsp = DspPipeline::new();
        let cfg = DspConfig::default();
        for _ in 0..10 {
            let mut frame = vec![0.0f32; OPUS_FRAME];
            dsp.process_frame(&mut frame, &cfg, 0.0, false);
        }
        let mut in_energy = 0.0f64;
        let mut out_energy = 0.0f64;
        // Frame 0: press thump (145 Hz + 1600 Hz snap), frames 1..4: gap, frame 4: release click,
        // frames 5..10: drain lookahead buffer.
        for f in 0..10 {
            let mut frame = if f == 0 || f == 4 {
                (0..OPUS_FRAME)
                    .map(|i| {
                        let t = i as f32 / 48000.0;
                        let env = (-t * 150.0).exp();
                        let thump = (t * 145.0 * std::f32::consts::TAU).sin() * 0.22;
                        let snap = (t * 1600.0 * std::f32::consts::TAU).sin() * 0.14;
                        (thump + snap) * env
                    })
                    .collect::<Vec<_>>()
            } else {
                vec![0.0f32; OPUS_FRAME]
            };
            in_energy += frame.iter().map(|s| (*s as f64) * (*s as f64)).sum::<f64>();
            dsp.process_frame(&mut frame, &cfg, 0.0, false);
            out_energy += frame.iter().map(|s| (*s as f64) * (*s as f64)).sum::<f64>();
        }
        let reduction_db = 10.0 * (in_energy / out_energy.max(1e-12)).log10();
        assert!(
            reduction_db > 25.0,
            "Expected >25 dB trackpad press+release suppression, got {reduction_db:.1} dB"
        );
    }
}
