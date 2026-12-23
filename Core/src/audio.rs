use crate::dsp::{DspConfig, DspPipeline, OPUS_FRAME};
use anyhow::{anyhow, Context, Result};
use audiopus::coder::Encoder;
use cpal::{
    traits::{DeviceTrait, HostTrait, StreamTrait},
    SampleFormat, Stream,
};
use std::collections::{HashMap, VecDeque};
use std::sync::{
    atomic::{AtomicBool, AtomicU32, AtomicU8, Ordering},
    Arc, Mutex,
};
use std::time::{Duration, Instant};
use tokio::sync::mpsc;
use tsclientlib::{
    audio::{AudioHandler, Error as QueueError},
    ClientId,
};
use tsproto_packets::packets::{AudioData, CodecType, Direction, InAudioBuf, OutAudio, OutPacket};

pub const FRAME: usize = OPUS_FRAME;
const TEST_TONE_SAMPLES: u32 = 48000 * 4 / 5;
const LOOPBACK_CAPACITY: usize = 48000 / 2;

pub struct DeviceList {
    pub inputs: Vec<String>,
    pub outputs: Vec<String>,
    pub default_input: String,
    pub default_output: String,
}

pub fn list_audio_devices() -> DeviceList {
    let host = cpal::default_host();
    let default_input = host
        .default_input_device()
        .and_then(|d| d.description().ok().map(|desc| desc.name().to_owned()))
        .unwrap_or_default();
    let default_output = host
        .default_output_device()
        .and_then(|d| d.description().ok().map(|desc| desc.name().to_owned()))
        .unwrap_or_default();
    let inputs = host
        .input_devices()
        .map(|devs| {
            devs.filter_map(|d| d.description().ok().map(|desc| desc.name().to_owned()))
                .collect()
        })
        .unwrap_or_default();
    let outputs = host
        .output_devices()
        .map(|devs| {
            devs.filter_map(|d| d.description().ok().map(|desc| desc.name().to_owned()))
                .collect()
        })
        .unwrap_or_default();
    DeviceList {
        inputs,
        outputs,
        default_input,
        default_output,
    }
}

fn pick_input_device(preferred: &str) -> Result<cpal::Device> {
    let host = cpal::default_host();
    if !preferred.is_empty() && preferred != "default" {
        if let Ok(devs) = host.input_devices() {
            for d in devs {
                if d.description()
                    .ok()
                    .map(|desc| desc.name() == preferred)
                    .unwrap_or(false)
                {
                    return Ok(d);
                }
            }
        }
    }
    host.default_input_device().context("没有可用的麦克风")
}

fn pick_output_device(preferred: &str) -> Result<cpal::Device> {
    let host = cpal::default_host();
    if !preferred.is_empty() && preferred != "default" {
        if let Ok(devs) = host.output_devices() {
            for d in devs {
                if d.description()
                    .ok()
                    .map(|desc| desc.name() == preferred)
                    .unwrap_or(false)
                {
                    return Ok(d);
                }
            }
        }
    }
    host.default_output_device().context("没有可用的输出设备")
}

pub struct Audio {
    playback: Option<Stream>,
    capture: Option<Stream>,
    capture_device_name: String,
    playback_device_name: String,
    pub gate: Arc<AtomicBool>,
    pub transmitting: Arc<AtomicBool>,
    pub mic_test: Arc<AtomicBool>,
    pub volume: Arc<AtomicU32>,
    pub codec: Arc<AtomicU8>,
    pub output_rms: Arc<AtomicU32>,
    pub dsp_config: Arc<Mutex<DspConfig>>,
    tone: Arc<AtomicU32>,
    loopback: Arc<Mutex<VecDeque<f32>>>,
    client_volumes: Arc<Mutex<HashMap<ClientId, f32>>>,
    handler: Arc<Mutex<AudioHandler<ClientId>>>,
    sender: mpsc::Sender<OutPacket>,
}

impl Audio {
    pub fn new(sender: mpsc::Sender<OutPacket>) -> Self {
        Self {
            playback: None,
            capture: None,
            capture_device_name: String::new(),
            playback_device_name: String::new(),
            gate: Arc::new(AtomicBool::new(false)),
            transmitting: Arc::new(AtomicBool::new(false)),
            mic_test: Arc::new(AtomicBool::new(false)),
            volume: Arc::new(AtomicU32::new(1f32.to_bits())),
            codec: Arc::new(AtomicU8::new(0)),
            output_rms: Arc::new(AtomicU32::new(0f32.to_bits())),
            dsp_config: Arc::new(Mutex::new(DspConfig::default())),
            tone: Arc::new(AtomicU32::new(0)),
            loopback: Arc::new(Mutex::new(VecDeque::with_capacity(LOOPBACK_CAPACITY))),
            client_volumes: Arc::new(Mutex::new(HashMap::new())),
            handler: Arc::new(Mutex::new(AudioHandler::new())),
            sender,
        }
    }

    pub fn set_client_volume(&self, client: ClientId, volume: f32) {
        let clamped = volume.clamp(0.0, 2.0);
        if let Ok(mut map) = self.client_volumes.lock() {
            if (clamped - 1.0).abs() < 0.005 {
                map.remove(&client);
            } else {
                map.insert(client, clamped);
            }
        }
        if let Ok(mut handler) = self.handler.lock() {
            if let Some(queue) = handler.get_mut_queues().get_mut(&client) {
                queue.volume = clamped;
            }
        }
    }

    pub fn clear_client_volumes(&self) {
        if let Ok(mut map) = self.client_volumes.lock() {
            map.clear();
        }
    }

    pub fn update_dsp(&self, cfg: DspConfig) {
        if let Ok(mut guard) = self.dsp_config.lock() {
            *guard = cfg;
        }
    }

    pub fn start_playback(&mut self, preferred_device: &str) -> Result<()> {
        if self.playback.is_some() && self.playback_device_name == preferred_device {
            return Ok(());
        }
        self.playback = None;
        let device = pick_output_device(preferred_device)?;
        let config = device.default_output_config()?;
        let channels = config.channels() as usize;
        let rate = config.sample_rate();
        let handler = self.handler.clone();
        let volume = self.volume.clone();
        let mut render = Renderer::new(
            handler,
            volume,
            self.tone.clone(),
            self.loopback.clone(),
            self.transmitting.clone(),
            self.dsp_config.clone(),
            self.output_rms.clone(),
            channels,
            rate,
        );
        let err = |e| {
            let msg = format!("{e}");
            let lower = msg.to_lowercase();
            if lower.contains("device changed")
                || lower.contains("invalidated")
                || lower.contains("no longer available")
            {
                crate::emit(serde_json::json!({"type":"audioDeviceChanged", "kind":"output"}));
            } else {
                crate::emit(
                    serde_json::json!({"type":"audioError", "message": format!("输出设备错误：{msg}")}),
                );
            }
        };
        let stream = match config.sample_format() {
            SampleFormat::F32 => device.build_output_stream(
                config.config(),
                move |data: &mut [f32], _| render.fill(data),
                err,
                None,
            )?,
            SampleFormat::I16 => device.build_output_stream(
                config.config(),
                move |data: &mut [i16], _| render.fill(data),
                err,
                None,
            )?,
            SampleFormat::U16 => device.build_output_stream(
                config.config(),
                move |data: &mut [u16], _| render.fill(data),
                err,
                None,
            )?,
            other => return Err(anyhow!("输出设备的音频格式暂不支持：{other:?}")),
        };
        stream.play()?;
        self.playback = Some(stream);
        self.playback_device_name = preferred_device.to_owned();
        let name = device
            .description()
            .map(|d| d.name().to_owned())
            .unwrap_or_else(|_| "系统默认输出设备".into());
        crate::emit(serde_json::json!({"type":"audioDevice", "name":name}));
        Ok(())
    }

    pub fn test_output(&mut self, volume: f32, preferred_device: &str) -> Result<()> {
        self.volume
            .store(volume.clamp(0.0, 1.5).to_bits(), Ordering::Relaxed);
        self.start_playback(preferred_device)?;
        self.tone.store(TEST_TONE_SAMPLES, Ordering::Relaxed);
        Ok(())
    }

    pub fn set_capture(
        &mut self,
        enabled: bool,
        warm: bool,
        mic_test: bool,
        preferred_device: &str,
    ) -> Result<()> {
        self.mic_test.store(mic_test, Ordering::SeqCst);
        let need_stream = enabled || warm || mic_test;
        self.gate.store(enabled, Ordering::SeqCst);
        if !need_stream {
            self.transmitting.store(false, Ordering::SeqCst);
            self.capture = None;
            self.capture_device_name.clear();
            if let Ok(mut lb) = self.loopback.lock() {
                lb.clear();
            }
            return Ok(());
        }
        if !enabled && !mic_test {
            self.transmitting.store(false, Ordering::SeqCst);
        }
        if self.capture.is_some() && self.capture_device_name != preferred_device {
            self.capture = None;
        }
        if self.capture.is_none() {
            let device = pick_input_device(preferred_device)?;
            let config = device.default_input_config()?;
            let mut encoder = Capture::new(
                self.sender.clone(),
                self.gate.clone(),
                self.transmitting.clone(),
                self.mic_test.clone(),
                self.codec.clone(),
                self.output_rms.clone(),
                self.dsp_config.clone(),
                self.loopback.clone(),
                config.channels() as usize,
                config.sample_rate(),
            )?;
            let err = |e| {
                let msg = format!("{e}");
                let lower = msg.to_lowercase();
                if lower.contains("device changed")
                    || lower.contains("invalidated")
                    || lower.contains("no longer available")
                {
                    crate::emit(serde_json::json!({"type":"audioDeviceChanged", "kind":"input"}));
                } else {
                    crate::emit(
                        serde_json::json!({"type":"audioError", "capture":true, "message":format!("麦克风错误：{msg}")}),
                    );
                }
            };
            let stream = match config.sample_format() {
                SampleFormat::F32 => device.build_input_stream(
                    config.config(),
                    move |data: &[f32], _| encoder.read(data),
                    err,
                    None,
                )?,
                SampleFormat::I16 => device.build_input_stream(
                    config.config(),
                    move |data: &[i16], _| encoder.read(data),
                    err,
                    None,
                )?,
                SampleFormat::U16 => device.build_input_stream(
                    config.config(),
                    move |data: &[u16], _| encoder.read(data),
                    err,
                    None,
                )?,
                other => return Err(anyhow!("麦克风的音频格式暂不支持：{other:?}")),
            };
            stream.play()?;
            self.capture = Some(stream);
            self.capture_device_name = preferred_device.to_owned();
        }
        Ok(())
    }

    pub fn reset(&self) {
        if let Ok(mut h) = self.handler.lock() {
            h.reset();
        }
        if let Ok(mut lb) = self.loopback.lock() {
            lb.clear();
        }
    }

    pub fn receive(&self, client: ClientId, packet: InAudioBuf) -> Result<()> {
        let mut handler = self.handler.lock().map_err(|_| anyhow!("音频队列不可用"))?;
        let res = receive_packet(&mut handler, client, packet);
        let gain = self
            .client_volumes
            .lock()
            .ok()
            .and_then(|m| m.get(&client).copied())
            .unwrap_or(1.0);
        if let Some(queue) = handler.get_mut_queues().get_mut(&client) {
            queue.volume = gain;
        }
        res
    }
}

fn receive_packet(
    handler: &mut AudioHandler<ClientId>,
    client: ClientId,
    packet: InAudioBuf,
) -> Result<()> {
    let backup = packet.raw_data().to_vec();
    match handler.handle_packet(client, packet) {
        Ok(_) | Err(QueueError::Duplicate(_)) => Ok(()),
        Err(QueueError::TooLate { wanted, got }) => {
            if got.wrapping_sub(wanted) < 0x8000 {
                handler.get_mut_queues().remove(&client);
                handler.handle_packet(client, InAudioBuf::try_new(Direction::S2C, backup)?)?;
            }
            Ok(())
        }
        Err(QueueError::QueueFull) => {
            handler.get_mut_queues().remove(&client);
            handler.handle_packet(client, InAudioBuf::try_new(Direction::S2C, backup)?)?;
            Ok(())
        }
        Err(error) => Err(error.into()),
    }
}

pub fn test_output_offline(volume: f32, preferred_device: String) {
    std::thread::spawn(move || {
        let (sender, _receiver) = mpsc::channel(1);
        let mut audio = Audio::new(sender);
        if let Err(error) = audio.test_output(volume, &preferred_device) {
            crate::emit(
                serde_json::json!({"type":"audioError", "message":format!("无法测试扬声器：{error:#}")}),
            );
            return;
        }
        std::thread::sleep(std::time::Duration::from_millis(1100));
    });
}

struct Capture {
    encoder: Encoder,
    sender: mpsc::Sender<OutPacket>,
    gate: Arc<AtomicBool>,
    transmitting: Arc<AtomicBool>,
    mic_test: Arc<AtomicBool>,
    codec: Arc<AtomicU8>,
    output_rms: Arc<AtomicU32>,
    dsp_config: Arc<Mutex<DspConfig>>,
    loopback: Arc<Mutex<VecDeque<f32>>>,
    dsp: DspPipeline,
    channels: usize,
    step: f64,
    phase: f64,
    previous: f32,
    frame: Vec<f32>,
    output: [u8; 1275],
    last_meter_emit: Instant,
    was_transmitting: bool,
}

impl Capture {
    #[allow(clippy::too_many_arguments)]
    fn new(
        sender: mpsc::Sender<OutPacket>,
        gate: Arc<AtomicBool>,
        transmitting: Arc<AtomicBool>,
        mic_test: Arc<AtomicBool>,
        codec: Arc<AtomicU8>,
        output_rms: Arc<AtomicU32>,
        dsp_config: Arc<Mutex<DspConfig>>,
        loopback: Arc<Mutex<VecDeque<f32>>>,
        channels: usize,
        rate: u32,
    ) -> Result<Self> {
        Ok(Self {
            encoder: Encoder::new(
                audiopus::SampleRate::Hz48000,
                audiopus::Channels::Mono,
                audiopus::Application::Voip,
            )?,
            sender,
            gate,
            transmitting,
            mic_test,
            codec,
            output_rms,
            dsp_config,
            loopback,
            dsp: DspPipeline::new(),
            channels,
            step: 48000.0 / rate as f64,
            phase: 0.0,
            previous: 0.0,
            frame: Vec::with_capacity(FRAME),
            output: [0; 1275],
            last_meter_emit: Instant::now(),
            was_transmitting: false,
        })
    }

    fn read<T: cpal::Sample>(&mut self, data: &[T])
    where
        f32: cpal::FromSample<T>,
    {
        let gate_open = self.gate.load(Ordering::SeqCst);
        let testing = self.mic_test.load(Ordering::SeqCst);
        if !gate_open && !testing {
            self.frame.clear();
            self.phase = 0.0;
            self.dsp.reset();
            if self.was_transmitting {
                self.was_transmitting = false;
                self.transmitting.store(false, Ordering::SeqCst);
            }
            return;
        }
        for chunk in data.chunks_exact(self.channels) {
            let mono =
                chunk.iter().map(|v| v.to_sample::<f32>()).sum::<f32>() / self.channels as f32;
            self.phase += self.step;
            while self.phase >= 1.0 {
                self.phase -= 1.0;
                let weight = (1.0 - self.phase / self.step) as f32;
                self.frame
                    .push(self.previous + (mono - self.previous) * weight.clamp(0.0, 1.0));
                if self.frame.len() == FRAME {
                    let cfg = self
                        .dsp_config
                        .lock()
                        .map(|c| c.clone())
                        .unwrap_or_default();
                    let out_rms = f32::from_bits(self.output_rms.load(Ordering::Relaxed));
                    let metrics = self
                        .dsp
                        .process_frame(&mut self.frame, &cfg, out_rms, !testing);

                    let active_for_send = match cfg.activation_mode {
                        crate::dsp::ActivationMode::PushToTalk => {
                            gate_open && (!cfg.add_vad_to_ptt || metrics.voice_active)
                        }
                        crate::dsp::ActivationMode::Continuous => gate_open,
                        crate::dsp::ActivationMode::Vad => gate_open && metrics.voice_active,
                    };

                    if testing {
                        if let Ok(mut lb) = self.loopback.lock() {
                            for &s in &self.frame {
                                if lb.len() >= LOOPBACK_CAPACITY {
                                    lb.pop_front();
                                }
                                lb.push_back(s);
                            }
                        }
                    }

                    if active_for_send {
                        if let Ok(len) = self.encoder.encode_float(&self.frame, &mut self.output) {
                            let codec = if self.codec.load(Ordering::Relaxed) == 1 {
                                CodecType::OpusMusic
                            } else {
                                CodecType::OpusVoice
                            };
                            let _ = self.sender.try_send(OutAudio::new(&AudioData::C2S {
                                id: 0,
                                codec,
                                data: &self.output[..len],
                            }));
                        }
                    }

                    self.transmitting.store(active_for_send, Ordering::Relaxed);
                    self.was_transmitting = active_for_send;

                    if self.last_meter_emit.elapsed() >= Duration::from_millis(50) {
                        self.last_meter_emit = Instant::now();
                        crate::emit(serde_json::json!({
                            "type": "audioLevel",
                            "db": metrics.meter_db,
                            "vad": metrics.vad_prob,
                            "active": metrics.voice_active,
                            "transmitting": active_for_send
                        }));
                    }
                    self.frame.clear();
                }
            }
            self.previous = mono;
        }
    }
}

struct Renderer {
    handler: Arc<Mutex<AudioHandler<ClientId>>>,
    volume: Arc<AtomicU32>,
    tone: Arc<AtomicU32>,
    loopback: Arc<Mutex<VecDeque<f32>>>,
    transmitting: Arc<AtomicBool>,
    dsp_config: Arc<Mutex<DspConfig>>,
    output_rms: Arc<AtomicU32>,
    channels: usize,
    step: f64,
    position: f64,
    index: usize,
    buffer: [f32; FRAME * 2],
    current: [f32; 2],
    next: [f32; 2],
    duck_gain: f32,
}

impl Renderer {
    #[allow(clippy::too_many_arguments)]
    fn new(
        handler: Arc<Mutex<AudioHandler<ClientId>>>,
        volume: Arc<AtomicU32>,
        tone: Arc<AtomicU32>,
        loopback: Arc<Mutex<VecDeque<f32>>>,
        transmitting: Arc<AtomicBool>,
        dsp_config: Arc<Mutex<DspConfig>>,
        output_rms: Arc<AtomicU32>,
        channels: usize,
        rate: u32,
    ) -> Self {
        Self {
            handler,
            volume,
            tone,
            loopback,
            transmitting,
            dsp_config,
            output_rms,
            channels,
            step: 48000.0 / rate as f64,
            position: 0.0,
            index: FRAME,
            buffer: [0.0; FRAME * 2],
            current: [0.0; 2],
            next: [0.0; 2],
            duck_gain: 1.0,
        }
    }

    fn frame(&mut self) -> [f32; 2] {
        if self.index >= FRAME {
            self.buffer.fill(0.0);
            if let Ok(mut h) = self.handler.lock() {
                h.fill_buffer(&mut self.buffer);
            }
            self.index = 0;
        }
        let mut result = [self.buffer[self.index * 2], self.buffer[self.index * 2 + 1]];
        self.index += 1;

        // Mix local loopback mic test samples if available.
        if let Ok(mut lb) = self.loopback.try_lock() {
            if let Some(sample) = lb.pop_front() {
                result[0] += sample;
                result[1] += sample;
            }
        }

        let remaining = self.tone.load(Ordering::Relaxed);
        if remaining > 0 {
            let elapsed = TEST_TONE_SAMPLES - remaining;
            let envelope = (elapsed.min(remaining) as f32 / 1440.0).min(1.0);
            let tone =
                (elapsed as f32 * 660.0 * std::f32::consts::TAU / 48000.0).sin() * 0.12 * envelope;
            result[0] += tone;
            result[1] += tone;
            let _ = self.tone.compare_exchange(
                remaining,
                remaining - 1,
                Ordering::Relaxed,
                Ordering::Relaxed,
            );
        }
        result
    }

    fn fill<T: cpal::Sample + cpal::FromSample<f32>>(&mut self, data: &mut [T]) {
        let base_volume = f32::from_bits(self.volume.load(Ordering::Relaxed));
        let (duck_enabled, duck_db) = self
            .dsp_config
            .try_lock()
            .map(|c| (c.echo_reduction, c.ducking_db))
            .unwrap_or((false, 0.0));
        let target_duck = if duck_enabled && self.transmitting.load(Ordering::Relaxed) {
            10f32.powf(-duck_db.clamp(0.0, 30.0) / 20.0)
        } else {
            1.0
        };
        let mut rms_acc = 0.0f32;
        let mut rms_count = 0usize;
        for chunk in data.chunks_exact_mut(self.channels) {
            // Smooth ducking ramp to prevent clicks.
            let coef = if target_duck < self.duck_gain {
                0.015
            } else {
                0.0025
            };
            self.duck_gain += (target_duck - self.duck_gain) * coef;
            let volume = base_volume * self.duck_gain;

            let p = self.position as f32;
            let stereo = [
                self.current[0] * (1.0 - p) + self.next[0] * p,
                self.current[1] * (1.0 - p) + self.next[1] * p,
            ];
            let avg = (stereo[0] + stereo[1]) * 0.5 * volume;
            rms_acc += avg * avg;
            rms_count += 1;
            for (i, sample) in chunk.iter_mut().enumerate() {
                let value = if self.channels == 1 {
                    (stereo[0] + stereo[1]) * 0.5
                } else {
                    stereo[i.min(1)]
                };
                *sample = T::from_sample((value * volume).clamp(-1.0, 1.0));
            }
            self.position += self.step;
            while self.position >= 1.0 {
                self.position -= 1.0;
                self.current = self.next;
                self.next = self.frame();
            }
        }
        if rms_count > 0 {
            let rms = (rms_acc / rms_count as f32).sqrt();
            self.output_rms.store(rms.to_bits(), Ordering::Relaxed);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn voice_packet(id: u16, encoder: &mut Encoder) -> InAudioBuf {
        use tsproto_packets::packets::Direction;
        let frame: Vec<f32> = (0..FRAME)
            .map(|i| (i as f32 * 440.0 * std::f32::consts::TAU / 48000.0).sin() * 0.1)
            .collect();
        let mut bytes = [0u8; 1275];
        let len = encoder.encode_float(&frame, &mut bytes).unwrap();
        let packet = OutAudio::new(&AudioData::S2C {
            id,
            from: 7,
            codec: CodecType::OpusVoice,
            data: &bytes[..len],
        });
        InAudioBuf::try_new(Direction::S2C, packet.into_vec()).unwrap()
    }
    #[test]
    fn per_client_volume_updates_active_queue_and_clamps() {
        let (tx, _rx) = mpsc::channel(4);
        let audio = Audio::new(tx);
        let mut encoder = Encoder::new(
            audiopus::SampleRate::Hz48000,
            audiopus::Channels::Mono,
            audiopus::Application::Voip,
        )
        .unwrap();
        audio.set_client_volume(ClientId(7), 0.35);
        audio.receive(ClientId(7), voice_packet(1, &mut encoder)).unwrap();
        let q_vol = audio.handler.lock().unwrap().get_queues()[&ClientId(7)].volume;
        assert!((q_vol - 0.35).abs() < 0.001);
        audio.set_client_volume(ClientId(7), 5.0);
        let q_vol = audio.handler.lock().unwrap().get_queues()[&ClientId(7)].volume;
        assert!((q_vol - 2.0).abs() < 0.001);
        audio.set_client_volume(ClientId(7), 1.0);
        assert!(audio.client_volumes.lock().unwrap().is_empty());
    }
    #[test]
    fn startup_reorders_packets_before_playback() {
        let mut encoder = Encoder::new(
            audiopus::SampleRate::Hz48000,
            audiopus::Channels::Mono,
            audiopus::Application::Voip,
        )
        .unwrap();
        let mut handler = AudioHandler::<ClientId>::new();
        let first = voice_packet(20238, &mut encoder);
        let second = voice_packet(20239, &mut encoder);
        handler.handle_packet(ClientId(7), second).unwrap();
        let mut buffer = [0f32; FRAME * 2];
        handler.fill_buffer(&mut buffer);
        assert!(
            buffer.iter().all(|s| *s == 0.0),
            "Wait for jitter before consuming the first packet"
        );
        handler.handle_packet(ClientId(7), first).unwrap();
        handler
            .handle_packet(ClientId(7), voice_packet(20240, &mut encoder))
            .unwrap();
        handler.fill_buffer(&mut buffer);
        assert!(buffer.iter().map(|s| s * s).sum::<f32>() > 0.01);
    }
    #[test]
    fn local_test_tone_uses_playback_volume_and_stops() {
        let tone = Arc::new(AtomicU32::new(TEST_TONE_SAMPLES));
        let volume = Arc::new(AtomicU32::new(1f32.to_bits()));
        let handler = Arc::new(Mutex::new(AudioHandler::<ClientId>::new()));
        let mut renderer = Renderer::new(
            handler,
            volume.clone(),
            tone.clone(),
            Arc::new(Mutex::new(VecDeque::new())),
            Arc::new(AtomicBool::new(false)),
            Arc::new(Mutex::new(DspConfig::default())),
            Arc::new(AtomicU32::new(0f32.to_bits())),
            2,
            48000,
        );
        let mut output = [0f32; FRAME * 2];
        renderer.fill(&mut output);
        assert!(output.iter().map(|s| s * s).sum::<f32>() > 0.01);
        volume.store(0f32.to_bits(), Ordering::Relaxed);
        renderer.fill(&mut output);
        assert!(output.iter().all(|s| *s == 0.0));
        volume.store(1f32.to_bits(), Ordering::Relaxed);
        for _ in 0..41 {
            renderer.fill(&mut output);
        }
        assert_eq!(tone.load(Ordering::Relaxed), 0);
        assert!(output.iter().all(|s| *s == 0.0));
    }
    #[test]
    fn capture_packets_decode_and_mix_for_both_opus_codecs() {
        use tsproto_packets::packets::Direction;
        for music in [false, true] {
            let (tx, mut rx) = mpsc::channel(8);
            let gate = Arc::new(AtomicBool::new(true));
            let codec = Arc::new(AtomicU8::new(if music { 1 } else { 0 }));
            let cfg = DspConfig {
                activation_mode: crate::dsp::ActivationMode::Continuous,
                noise_suppression: false,
                typing_attenuation: false,
                echo_cancellation: false,
                ..Default::default()
            };
            let mut capture = Capture::new(
                tx,
                gate,
                Arc::new(AtomicBool::new(false)),
                Arc::new(AtomicBool::new(false)),
                codec,
                Arc::new(AtomicU32::new(0f32.to_bits())),
                Arc::new(Mutex::new(cfg)),
                Arc::new(Mutex::new(VecDeque::new())),
                1,
                48000,
            )
            .unwrap();
            let mut handler = AudioHandler::<ClientId>::new();
            for id in 0..6 {
                let frame: Vec<f32> = (0..FRAME)
                    .map(|i| ((i as f32 / 48000.0) * 440.0 * std::f32::consts::TAU).sin() * 0.1)
                    .collect();
                capture.read(&frame);
                let packet = rx.try_recv().unwrap();
                let incoming = InAudioBuf::try_new(Direction::C2S, packet.into_vec()).unwrap();
                if let AudioData::C2S { codec, data, .. } = incoming.data().data() {
                    assert_eq!(
                        *codec,
                        if music {
                            CodecType::OpusMusic
                        } else {
                            CodecType::OpusVoice
                        }
                    );
                    let server = OutAudio::new(&AudioData::S2C {
                        id,
                        from: 7,
                        codec: *codec,
                        data,
                    });
                    handler
                        .handle_packet(
                            ClientId(7),
                            InAudioBuf::try_new(Direction::S2C, server.into_vec()).unwrap(),
                        )
                        .unwrap();
                } else {
                    panic!("Expected client voice packet");
                }
            }
            let mut energy = 0f32;
            for _ in 0..8 {
                let mut buffer = [0f32; FRAME * 2];
                handler.fill_buffer(&mut buffer);
                assert!(buffer.iter().all(|s| s.is_finite()));
                energy += buffer.iter().map(|s| s * s).sum::<f32>();
            }
            assert!(
                energy > 0.01,
                "Encoded voice must decode to audible, finite PCM"
            );
        }
    }
    #[test]
    fn muted_capture_emits_nothing_then_encodes_exact_frames() {
        let (tx, mut rx) = mpsc::channel(8);
        let gate = Arc::new(AtomicBool::new(false));
        let cfg = DspConfig {
            activation_mode: crate::dsp::ActivationMode::Continuous,
            ..Default::default()
        };
        let mut c = Capture::new(
            tx,
            gate.clone(),
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicU8::new(0)),
            Arc::new(AtomicU32::new(0f32.to_bits())),
            Arc::new(Mutex::new(cfg)),
            Arc::new(Mutex::new(VecDeque::new())),
            2,
            48000,
        )
        .unwrap();
        c.read(&vec![0.1f32; FRAME * 2]);
        assert!(rx.try_recv().is_err());
        gate.store(true, Ordering::SeqCst);
        c.read(&vec![0.1f32; 500 * 2]);
        assert!(rx.try_recv().is_err());
        c.read(&vec![0.1f32; 460 * 2]);
        assert!(rx.try_recv().is_ok());
        assert!(rx.try_recv().is_err());
    }
    #[test]
    fn resamples_44100_and_discards_partial_frame_on_mute() {
        let (tx, mut rx) = mpsc::channel(8);
        let gate = Arc::new(AtomicBool::new(true));
        let cfg = DspConfig {
            activation_mode: crate::dsp::ActivationMode::Continuous,
            ..Default::default()
        };
        let mut c = Capture::new(
            tx,
            gate.clone(),
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicBool::new(false)),
            Arc::new(AtomicU8::new(0)),
            Arc::new(AtomicU32::new(0f32.to_bits())),
            Arc::new(Mutex::new(cfg)),
            Arc::new(Mutex::new(VecDeque::new())),
            1,
            44100,
        )
        .unwrap();
        c.read(&vec![0.1f32; 883]);
        assert!(rx.try_recv().is_ok());
        c.read(&vec![0.1f32; 400]);
        gate.store(false, Ordering::SeqCst);
        c.read(&[0.0]);
        gate.store(true, Ordering::SeqCst);
        c.read(&vec![0.1f32; 400]);
        assert!(rx.try_recv().is_err());
    }
}
