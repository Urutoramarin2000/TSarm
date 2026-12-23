mod audio;
mod chat;
mod dsp;

use anyhow::{anyhow, Context, Result};
use base64::prelude::*;
use chat::{ChatDelivery, PendingChat};
use dsp::DspConfig;
use futures::StreamExt;
use serde::Deserialize;
use serde_json::{json, Value};
use std::{
    collections::{HashMap, VecDeque},
    ffi::{CStr, CString},
    os::raw::c_char,
    path::PathBuf,
    sync::{atomic::Ordering, Mutex, OnceLock},
    time::{Duration, Instant},
};
use tokio::{io::AsyncReadExt, sync::mpsc};
use tsclientlib::{
    prelude::*, ChannelId, ClientId, Codec, Connection, DisconnectOptions, FiletransferHandle,
    Identity, MessageTarget, StreamItem,
};
use tsproto_packets::packets::AudioData;

static EVENTS: OnceLock<Mutex<VecDeque<Value>>> = OnceLock::new();
static COMMANDS: OnceLock<mpsc::UnboundedSender<Command>> = OnceLock::new();

pub(crate) fn emit(event: Value) {
    let queue = EVENTS.get_or_init(|| Mutex::new(VecDeque::new()));
    if let Ok(mut q) = queue.lock() {
        if event["type"] == "snapshot" {
            q.retain(|e| e["type"] != "snapshot");
        }
        if event["type"] == "audioLevel" {
            q.retain(|e| e["type"] != "audioLevel");
        }
        if q.len() >= 1024 {
            q.pop_front();
        }
        q.push_back(event);
    }
}

#[derive(Debug, Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Command {
    Connect {
        address: String,
        nickname: String,
        #[serde(default)]
        password: String,
        identity: Option<String>,
    },
    Disconnect,
    Join {
        channel: u64,
        #[serde(default)]
        password: String,
    },
    Chat {
        text: String,
        #[serde(default = "default_channel_scope")]
        scope: String,
        #[serde(default)]
        client: u16,
    },
    Poke {
        client: u16,
        #[serde(default)]
        text: String,
    },
    Away {
        away: bool,
        #[serde(default)]
        message: String,
    },
    ClientVolume {
        client: u16,
        volume: f32,
    },
    #[serde(rename_all = "camelCase")]
    Audio {
        microphone: bool,
        #[serde(default)]
        capture_warm: bool,
        deafened: bool,
        #[serde(default = "one")]
        volume: f32,
        #[serde(default)]
        capture_device: String,
        #[serde(default)]
        playback_device: String,
        #[serde(default)]
        mic_test: bool,
        #[serde(default)]
        dsp: DspConfig,
    },
    #[serde(rename_all = "camelCase")]
    MicTest {
        enabled: bool,
        #[serde(default)]
        capture_device: String,
        #[serde(default)]
        playback_device: String,
        #[serde(default = "one")]
        volume: f32,
        #[serde(default)]
        dsp: DspConfig,
    },
    #[serde(rename_all = "camelCase")]
    TestOutput {
        #[serde(default = "one")]
        volume: f32,
        #[serde(default)]
        playback_device: String,
    },
    ListDevices,
    #[serde(rename_all = "camelCase")]
    ReopenAudio {
        kind: String,
        #[serde(default)]
        capture_device: String,
        #[serde(default)]
        playback_device: String,
    },
    DownloadFile {
        #[serde(default)]
        channel: u64,
        path: String,
        dest: String,
        kind: String,
        key: String,
    },
    RequestClientInfo {
        client: u16,
    },
    RequestChannelInfo {
        channel: u64,
    },
    RequestServerInfo,
}

fn one() -> f32 {
    1.0
}

fn default_channel_scope() -> String {
    "channel".into()
}

struct PendingDownload {
    dest: PathBuf,
    kind: String,
    key: String,
}

#[no_mangle]
pub extern "C" fn qs_initialize() {
    COMMANDS.get_or_init(|| {
        let (tx, mut rx) = mpsc::unbounded_channel();
        std::thread::Builder::new()
            .name("QuietSpeak protocol".into())
            .spawn(move || {
                let runtime = match tokio::runtime::Builder::new_current_thread()
                    .enable_all()
                    .build()
                {
                    Ok(r) => r,
                    Err(e) => {
                        emit(json!({"type":"fatal","message":e.to_string()}));
                        return;
                    }
                };
                runtime.block_on(async {
                    let mut offline_audio: Option<audio::Audio> = None;
                    while let Some(command) = rx.recv().await {
                        match command {
                            Command::Connect {
                                address,
                                nickname,
                                password,
                                identity,
                            } => {
                                offline_audio = None;
                                if let Err(e) =
                                    session(address, nickname, password, identity, &mut rx).await
                                {
                                    emit(json!({"type":"error", "message":format!("{e:#}")}));
                                }
                                emit(json!({"type":"disconnected"}));
                            }
                            Command::TestOutput {
                                volume,
                                playback_device,
                            } => {
                                audio::test_output_offline(volume, playback_device);
                            }
                            Command::ListDevices => {
                                emit_devices();
                            }
                            Command::ReopenAudio {
                                kind,
                                capture_device,
                                playback_device,
                            } => {
                                if let Some(a) = offline_audio.as_mut() {
                                    if kind == "output" {
                                        let _ = a.start_playback(&playback_device);
                                    } else {
                                        let _ = a.set_capture(false, false, false, &capture_device);
                                        let _ = a.set_capture(false, false, true, &capture_device);
                                    }
                                }
                            }
                            Command::MicTest {
                                enabled,
                                capture_device,
                                playback_device,
                                volume,
                                dsp,
                            } => {
                                if enabled {
                                    let a = offline_audio.get_or_insert_with(|| {
                                        let (tx, _rx) = mpsc::channel(1);
                                        audio::Audio::new(tx)
                                    });
                                    a.volume
                                        .store(volume.clamp(0.0, 1.5).to_bits(), Ordering::Relaxed);
                                    a.update_dsp(dsp);
                                    if let Err(e) = a.start_playback(&playback_device) {
                                        emit(json!({"type":"audioError","message":format!("无法开启输出设备：{e:#}")}));
                                    }
                                    if let Err(e) = a.set_capture(false, false, true, &capture_device) {
                                        emit(json!({"type":"audioError","capture":true,"message":format!("无法开启麦克风测试：{e:#}")}));
                                        offline_audio = None;
                                    }
                                } else {
                                    offline_audio = None;
                                }
                            }
                            Command::Audio {
                                volume,
                                dsp,
                                ..
                            } => {
                                if let Some(a) = offline_audio.as_ref() {
                                    a.volume
                                        .store(volume.clamp(0.0, 1.5).to_bits(), Ordering::Relaxed);
                                    a.update_dsp(dsp);
                                }
                            }
                            _ => {}
                        }
                    }
                });
            })
            .expect("Cannot create protocol thread");
        tx
    });
}

fn emit_devices() {
    let list = audio::list_audio_devices();
    emit(json!({
        "type": "devices",
        "inputs": list.inputs,
        "outputs": list.outputs,
        "defaultInput": list.default_input,
        "defaultOutput": list.default_output,
    }));
}

/// The caller owns the UTF-8 C string and keeps it alive for this call only.
///
/// # Safety
/// A non-null pointer must refer to a readable, NUL-terminated string for the
/// duration of this call. The input is borrowed and is never freed by Rust.
#[no_mangle]
pub unsafe extern "C" fn qs_command(command: *const c_char) {
    if command.is_null() {
        return;
    }
    qs_initialize();
    let command = match CStr::from_ptr(command)
        .to_str()
        .ok()
        .and_then(|s| serde_json::from_str::<Command>(s).ok())
    {
        Some(c) => c,
        None => {
            emit(json!({"type":"error","message":"无效的客户端命令"}));
            return;
        }
    };
    if let Some(tx) = COMMANDS.get() {
        let _ = tx.send(command);
    }
}

/// Returns an owned JSON array. Always release it using qs_free_string.
#[no_mangle]
pub extern "C" fn qs_poll() -> *mut c_char {
    let queue = EVENTS.get_or_init(|| Mutex::new(VecDeque::new()));
    let items: Vec<_> = queue
        .lock()
        .map(|mut q| q.drain(..).collect())
        .unwrap_or_default();
    CString::new(serde_json::to_string(&items).unwrap_or_else(|_| "[]".into()))
        .unwrap()
        .into_raw()
}

/// Release an owned string returned by `qs_poll`.
///
/// # Safety
/// A non-null pointer must have been returned by `qs_poll` and must not have
/// been freed previously. The caller must stop using the string after this call.
#[no_mangle]
pub unsafe extern "C" fn qs_free_string(value: *mut c_char) {
    if !value.is_null() {
        drop(CString::from_raw(value));
    }
}

async fn session(
    address: String,
    nickname: String,
    password: String,
    saved: Option<String>,
    rx: &mut mpsc::UnboundedReceiver<Command>,
) -> Result<()> {
    let identity = match saved {
        Some(s) if !s.is_empty() => {
            serde_json::from_str::<Identity>(&s).context("保存的身份无法读取，请检查钥匙串")?
        }
        _ => Identity::create(),
    };
    emit(json!({"type":"identity", "value":serde_json::to_string(&identity)?}));
    emit(json!({"type":"log", "level":"info", "text":format!("Trying to resolve hostname {}", address)}));
    let mut con = Connection::build(address.clone())
        .name(nickname.clone())
        .password(password)
        .identity(identity)
        .input_muted(true)
        .output_muted(false)
        .connect()?;
    emit(json!({"type":"log", "level":"info", "text":format!("Trying to connect to server on {}", address)}));
    let (audio_tx, mut audio_rx) = mpsc::channel(8);
    let mut audio = audio::Audio::new(audio_tx);
    let mut connected = false;
    let mut subscribing = false;
    let mut connecting_since = Instant::now();
    let mut requested_mic = false;
    let mut capture_warm = false;
    let mut deafened = false;
    let mut last_sent_mute_state: Option<(bool, bool)> = None;
    let mut mic_test = false;
    let mut capture_device = String::new();
    let mut playback_device = String::new();
    let mut chat_delivery = ChatDelivery::default();
    let mut speakers: HashMap<ClientId, Instant> = HashMap::new();
    let mut downloads: HashMap<FiletransferHandle, PendingDownload> = HashMap::new();
    let mut last_channel = ChannelId(0);
    let mut heartbeat = tokio::time::interval(Duration::from_millis(250));

    loop {
        tokio::select! {
            cmd = rx.recv() => {
                let Some(cmd) = cmd else { break; };
                match cmd {
                    Command::Disconnect => break,
                    Command::Connect { .. } => emit(json!({"type":"error","message":"请先断开当前连接"})),
                    Command::ListDevices => emit_devices(),
                    Command::ReopenAudio {
                        kind,
                        capture_device: cap_dev,
                        playback_device: play_dev,
                    } => {
                        if !cap_dev.is_empty() {
                            capture_device = cap_dev;
                        }
                        if !play_dev.is_empty() {
                            playback_device = play_dev;
                        }
                        if kind == "output" {
                            if let Err(e) = audio.start_playback(&playback_device) {
                                emit(json!({"type":"audioError","message":format!("无法切换输出设备：{e:#}")}));
                            }
                        } else {
                            let _ = audio.set_capture(false, false, false, &capture_device);
                            if let Err(e) = audio.set_capture(requested_mic, capture_warm, mic_test, &capture_device) {
                                emit(json!({"type":"audioError","capture":true,"message":format!("无法切换输入设备：{e:#}")}));
                            }
                        }
                    }
                    Command::TestOutput { volume, playback_device: dev } => {
                        let target = if dev.is_empty() { &playback_device } else { &dev };
                        if let Err(e) = audio.test_output(volume, target) {
                            emit(json!({"type":"audioError","message":format!("无法测试扬声器：{e:#}")}));
                        }
                    }
                    Command::Join { channel, password } => {
                        let result: Result<()> = (|| {
                            let s = con.get_state()?;
                            let own = s.clients.get(&s.own_client).context("尚未连接")?;
                            own.client_move(ChannelId(channel)).set_password(&password).send_with_result(&mut con)?;
                            Ok(())
                        })();
                        if let Err(e) = result {
                            emit(json!({"type":"error","message":e.to_string()}));
                        }
                    }
                    Command::Chat { text, scope, client } => {
                        let result: Result<()> = (|| {
                            if text.trim().is_empty() || text.len() > 1024 {
                                return Err(anyhow!("消息需要在 1–1024 字节以内"));
                            }
                            let s = con.get_state()?;
                            let own = s.clients.get(&s.own_client).context("尚未连接")?;
                            let target = match scope.as_str() {
                                "server" => MessageTarget::Server,
                                "private" => MessageTarget::Client(ClientId(client)),
                                _ => MessageTarget::Channel,
                            };
                            let chat = PendingChat {
                                text: text.clone(),
                                channel: own.channel.0,
                                nickname: own.name.clone(),
                                own: own.id.0,
                                scope: scope.clone(),
                                target_client: client,
                            };
                            let handle = s.send_message(target, &text).send_with_result(&mut con)?;
                            chat_delivery.track(handle, chat);
                            Ok(())
                        })();
                        if let Err(e) = result {
                            emit(json!({"type":"error","message":e.to_string()}));
                        }
                    }
                    Command::Poke { client, text } => {
                        let result: Result<()> = (|| {
                            let s = con.get_state()?;
                            let target = s.clients.get(&ClientId(client)).context("找不到该用户")?;
                            target.poke(&text).send_with_result(&mut con)?;
                            Ok(())
                        })();
                        if let Err(e) = result {
                            emit(json!({"type":"error","message":e.to_string()}));
                        }
                    }
                    Command::Away { away, message } => {
                        if let Ok(state) = con.get_state() {
                            let msg = if away { Some(message.as_str()) } else { None };
                            if let Err(e) = state.client_update().set_away(msg).send_with_result(&mut con) {
                                emit(json!({"type":"error","message":e.to_string()}));
                            }
                        }
                    }
                    Command::ClientVolume { client, volume } => {
                        audio.set_client_volume(ClientId(client), volume);
                    }
                    Command::DownloadFile { channel, path, dest, kind, key } => {
                        if connected {
                            match con.download_file(ChannelId(channel), &path, None, None) {
                                Ok(handle) => {
                                    downloads.insert(handle, PendingDownload {
                                        dest: PathBuf::from(dest),
                                        kind,
                                        key,
                                    });
                                }
                                Err(e) => {
                                    emit(json!({"type":"fileFailed","kind":kind,"key":key,"message":e.to_string()}));
                                }
                            }
                        }
                    }
                    Command::RequestClientInfo { client } => {
                        if let Ok(state) = con.get_state() {
                            if let Some(c) = state.clients.get(&ClientId(client)) {
                                let _ = c.connection_info().send(&mut con);
                            }
                        }
                    }
                    Command::RequestChannelInfo { channel } => {
                        if let Ok(state) = con.get_state() {
                            if let Some(ch) = state.channels.get(&ChannelId(channel)) {
                                let _ = ch.description().send(&mut con);
                            }
                        }
                    }
                    Command::RequestServerInfo => {
                        if let Ok(state) = con.get_state() {
                            let _ = state.server.connection_info().send(&mut con);
                        }
                    }
                    Command::MicTest {
                        enabled,
                        capture_device: cap_dev,
                        playback_device: play_dev,
                        volume,
                        dsp,
                    } => {
                        mic_test = enabled;
                        if !cap_dev.is_empty() {
                            capture_device = cap_dev;
                        }
                        if !play_dev.is_empty() {
                            playback_device = play_dev;
                        }
                        audio.volume.store(volume.clamp(0.0, 1.5).to_bits(), Ordering::Relaxed);
                        audio.update_dsp(dsp);
                        if enabled {
                            let _ = audio.start_playback(&playback_device);
                        }
                        if let Err(e) = audio.set_capture(requested_mic, capture_warm, mic_test, &capture_device) {
                            mic_test = false;
                            emit(json!({"type":"audioError","capture":true,"message":format!("无法开启麦克风测试：{e:#}")}));
                        }
                    }
                    Command::Audio {
                        microphone,
                        capture_warm: new_warm,
                        deafened: new_deaf,
                        volume,
                        capture_device: cap_dev,
                        playback_device: play_dev,
                        mic_test: new_test,
                        dsp,
                    } => {
                        audio.volume.store(volume.clamp(0.0, 1.5).to_bits(), Ordering::Relaxed);
                        audio.update_dsp(dsp);
                        let play_changed = !play_dev.is_empty() && play_dev != playback_device;
                        if !cap_dev.is_empty() {
                            capture_device = cap_dev;
                        }
                        if !play_dev.is_empty() {
                            playback_device = play_dev;
                        }
                        if play_changed && connected {
                            let _ = audio.start_playback(&playback_device);
                        }
                        deafened = new_deaf;
                        mic_test = new_test;
                        if deafened {
                            audio.reset();
                        }
                        let opus = con.get_state().ok().and_then(|s| {
                            s.clients.get(&s.own_client)
                                .and_then(|c| s.channels.get(&c.channel))
                        }).map(|c| matches!(c.codec, Codec::OpusVoice | Codec::OpusMusic)).unwrap_or(false);
                        requested_mic = microphone && !deafened;
                        capture_warm = new_warm && !deafened && opus;
                        if requested_mic && !opus {
                            requested_mic = false;
                            emit(json!({"type":"audioError","capture":true,"message":"当前频道使用旧版编码，仅支持 Opus 语音频道"}));
                        }
                        if let Err(e) = audio.set_capture(requested_mic, capture_warm, mic_test, &capture_device) {
                            requested_mic = false;
                            let _ = audio.set_capture(false, false, mic_test, &capture_device);
                            emit(json!({"type":"audioError","capture":true,"message":format!("无法开启麦克风：{e:#}")}));
                        }
                        while audio_rx.try_recv().is_ok() {}
                        let next_mute_state = (!requested_mic, deafened);
                        if connected && last_sent_mute_state != Some(next_mute_state) {
                            if let Ok(state) = con.get_state() {
                                if let Err(e) = state.client_update()
                                    .set_input_muted(next_mute_state.0)
                                    .set_output_muted(next_mute_state.1)
                                    .send_with_result(&mut con)
                                {
                                    emit(json!({"type":"error","message":e.to_string()}));
                                } else {
                                    last_sent_mute_state = Some(next_mute_state);
                                }
                            }
                        }
                        emit(json!({"type":"audioState","microphone":requested_mic,"deafened":deafened}));
                    }
                }
            }
            packet = audio_rx.recv() => {
                if let Some(packet) = packet {
                    if requested_mic && !deafened && connected && con.can_send_audio() {
                        if let Err(e) = con.send_audio(packet) {
                            emit(json!({"type":"audioError","message":e.to_string()}));
                        }
                    }
                }
            }
            event = async { con.events().next().await } => {
                let Some(event) = event else { break; };
                match event? {
                    StreamItem::BookEvents(events) => {
                        if !connected && con.get_state().is_ok() {
                            connected = true;
                            if let Ok(s) = con.get_state() {
                                emit(json!({"type":"log","level":"server","text":s.server.name}));
                                emit(json!({"type":"log","level":"connected","text":format!("Connected to Server: \"{}\"", s.server.name)}));
                                last_channel = s.clients.get(&s.own_client).map(|c| c.channel).unwrap_or(ChannelId(0));
                            }
                            emit(json!({"type":"connected"}));
                            emit(json!({"type":"sound","event":"CONNECTION_CONNECTED"}));
                            if let Err(e) = audio.start_playback(&playback_device) {
                                emit(json!({"type":"audioError","message":format!("无法播放语音：{e:#}")}));
                            }
                        }
                        if connected && !subscribing {
                            subscribing = true;
                            con.get_state()?.server.set_subscribed(true).send_with_result(&mut con)?;
                        }
                        if let Ok(state) = con.get_state() {
                            let own = Some(state.own_client);
                            let channel = state.clients.get(&state.own_client).map(|c| c.channel.0).unwrap_or(0);
                            for event in &events {
                                if let Some(message) = chat::notification(event, own, channel) {
                                    emit(message);
                                }
                                for item in chat::sound_and_log(event, state, last_channel) {
                                    emit(item);
                                }
                            }
                            last_channel = ChannelId(channel);
                        }
                        publish_snapshot(&con, &audio);
                    }
                    StreamItem::Audio(packet) => {
                        let from = match packet.data().data() {
                            AudioData::S2C { from, .. } | AudioData::S2CWhisper { from, .. } => ClientId(*from),
                            _ => continue,
                        };
                        if !deafened && con.can_receive_audio() {
                            if speakers.get(&from).map(|t| t.elapsed() > Duration::from_millis(150)).unwrap_or(true) {
                                emit(json!({"type":"speaking","client":from.0}));
                                speakers.insert(from, Instant::now());
                            }
                            if let Err(e) = audio.receive(from, packet) {
                                emit(json!({"type":"audioError","message":format!("音频解码失败：{e}")}));
                            }
                        }
                    }
                    StreamItem::FileDownload(handle, result) => {
                        if let Some(pending) = downloads.remove(&handle) {
                            let max_size = result.size.min(2 * 1024 * 1024);
                            tokio::spawn(async move {
                                let mut stream = result.stream.take(max_size);
                                let mut buf = Vec::with_capacity(max_size as usize);
                                let read = tokio::time::timeout(
                                    Duration::from_secs(10),
                                    stream.read_to_end(&mut buf),
                                ).await;
                                match read {
                                    Ok(Ok(_)) if !buf.is_empty() => {
                                        if let Some(parent) = pending.dest.parent() {
                                            let _ = tokio::fs::create_dir_all(parent).await;
                                        }
                                        if tokio::fs::write(&pending.dest, &buf).await.is_ok() {
                                            emit(json!({
                                                "type": "fileReady",
                                                "kind": pending.kind,
                                                "key": pending.key,
                                                "path": pending.dest.to_string_lossy(),
                                            }));
                                        }
                                    }
                                    _ => {
                                        emit(json!({
                                            "type": "fileFailed",
                                            "kind": pending.kind,
                                            "key": pending.key,
                                        }));
                                    }
                                }
                            });
                        }
                    }
                    StreamItem::FiletransferFailed(handle, err) => {
                        if let Some(pending) = downloads.remove(&handle) {
                            emit(json!({
                                "type": "fileFailed",
                                "kind": pending.kind,
                                "key": pending.key,
                                "message": err.to_string(),
                            }));
                        }
                    }
                    StreamItem::IdentityLevelIncreasing(level) => {
                        emit(json!({"type":"status","message":format!("正在提升身份安全等级至 {level}…")}));
                    }
                    StreamItem::IdentityLevelIncreased => {
                        if let Some(id) = con.get_options().get_identity() {
                            emit(json!({"type":"identity","value":serde_json::to_string(id)?}));
                        }
                    }
                    StreamItem::DisconnectedTemporarily(_) => {
                        connected = false;
                        subscribing = false;
                        last_sent_mute_state = None;
                        connecting_since = Instant::now();
                        requested_mic = false;
                        audio.set_capture(false, false, mic_test, &capture_device)?;
                        audio.reset();
                        chat_delivery.clear();
                        downloads.clear();
                        emit(json!({"type":"sound","event":"CONNECTION_LOST_CONNECTION"}));
                        emit(json!({"type":"reconnecting"}));
                    }
                    StreamItem::MessageResult(handle, result) => {
                        if let Some(message) = chat_delivery.complete(handle, result.is_ok()) {
                            emit(message);
                        }
                        if let Err(e) = result {
                            emit(json!({"type":"error","message":format!("服务器拒绝操作：{e}")}));
                        }
                    }
                    StreamItem::AudioChange(_) => {
                        if !con.can_receive_audio() {
                            audio.reset();
                        }
                        emit(json!({"type":"talkPermission","allowed":con.can_send_audio()}));
                    }
                    _ => {}
                }
            }
            _ = heartbeat.tick() => {
                if !connected && connecting_since.elapsed() > Duration::from_secs(30) {
                    return Err(anyhow!("连接超时，请检查地址、UDP 端口和服务器状态"));
                }
            }
        }
    }
    audio.clear_client_volumes();
    audio.set_capture(false, false, false, &capture_device)?;
    audio.reset();
    if con.disconnect(DisconnectOptions::new()).is_ok() {
        let _ = tokio::time::timeout(Duration::from_secs(2), async {
            while con.events().next().await.is_some() {}
        })
        .await;
    }
    emit(json!({"type":"sound","event":"CONNECTION_DISCONNECTED"}));
    Ok(())
}

fn publish_snapshot(con: &Connection, audio: &audio::Audio) {
    emit(json!({"type":"talkPermission","allowed":con.can_send_audio()}));
    if let Ok(s) = con.get_state() {
        let current = s
            .clients
            .get(&s.own_client)
            .map(|c| c.channel.0)
            .unwrap_or(0);
        if let Some(channel) = s.channels.get(&ChannelId(current)) {
            audio.codec.store(
                if channel.codec == Codec::OpusMusic {
                    1
                } else {
                    0
                },
                Ordering::Relaxed,
            );
        }
        let channels: Vec<_> = s
            .channels
            .values()
            .map(|c| {
                json!({
                    "id": c.id.0,
                    "parent": c.parent.0,
                    "order": c.order.0,
                    "name": c.name,
                    "topic": c.topic,
                    "locked": c.has_password.unwrap_or(false),
                    "codec": format!("{:?}", c.codec),
                    "codecQuality": c.codec_quality,
                    "isDefault": c.is_default.unwrap_or(false),
                    "neededTalkPower": c.needed_talk_power.unwrap_or(0),
                    "iconId": c.icon.map(|i| i.0).unwrap_or(0),
                    "description": c.optional_data.as_ref().map(|d| d.description.clone()).unwrap_or_default(),
                    "subscribed": c.subscribed,
                })
            })
            .collect();
        let clients: Vec<_> = s
            .clients
            .values()
            .map(|c| {
                let mut sg: Vec<u64> = c.server_groups.iter().map(|g| g.0).collect();
                sg.sort();
                let uid_b64 = c
                    .uid
                    .as_ref()
                    .map(|u| BASE64_STANDARD.encode(&u.0))
                    .unwrap_or_default();
                let avatar_name = c.uid.as_ref().map(|u| u.as_avatar()).unwrap_or_default();
                json!({
                    "id": c.id.0,
                    "channel": c.channel.0,
                    "name": c.name,
                    "uid": uid_b64,
                    "avatarFile": avatar_name,
                    "avatarHash": c.avatar_hash,
                    "muted": c.input_muted,
                    "deafened": c.output_muted,
                    "outputOnlyMuted": c.output_only_muted,
                    "inputHardware": c.input_hardware_enabled,
                    "outputHardware": c.output_hardware_enabled,
                    "away": c.away_message.is_some(),
                    "awayMessage": c.away_message,
                    "isRecording": c.is_recording,
                    "isTalker": c.talk_power_granted,
                    "isPrioritySpeaker": c.is_priority_speaker,
                    "isChannelCommander": c.is_channel_commander,
                    "talkPower": c.talk_power,
                    "serverGroups": sg,
                    "channelGroup": c.channel_group.0,
                    "iconId": c.icon.0,
                    "country": c.country_code,
                    "description": c.description,
                    "version": c.optional_data.as_ref().map(|d| d.version.clone()).unwrap_or_default(),
                    "platform": c.optional_data.as_ref().map(|d| d.platform.clone()).unwrap_or_default(),
                    "connectedTimeMs": c.connection_data.as_ref().and_then(|d| d.connected_time).map(|d| d.whole_milliseconds().max(0) as u64).unwrap_or(0),
                    "idleTimeMs": c.connection_data.as_ref().map(|d| d.idle_time.whole_milliseconds().max(0) as u64).unwrap_or(0),
                    "pingMs": c.connection_data.as_ref().and_then(|d| d.ping).map(|d| d.whole_milliseconds().max(0) as u64).unwrap_or(0),
                })
            })
            .collect();
        let server_groups: Vec<_> = s
            .server_groups
            .values()
            .map(|g| {
                json!({
                    "id": g.id.0,
                    "name": g.name,
                    "iconId": g.icon.0,
                    "sortId": g.sort_id,
                })
            })
            .collect();
        let channel_groups: Vec<_> = s
            .channel_groups
            .values()
            .map(|g| {
                json!({
                    "id": g.id.0,
                    "name": g.name,
                    "iconId": g.icon.0,
                    "sortId": g.sort_id,
                })
            })
            .collect();
        let server_uid = s.server.public_key.get_uid();
        let server_info = json!({
            "name": s.server.name,
            "uid": server_uid,
            "welcome": s.server.welcome_message,
            "hostmessage": s.server.hostmessage,
            "platform": s.server.platform,
            "version": s.server.version,
            "maxClients": s.server.max_clients,
            "hostbannerUrl": s.server.hostbanner_url,
            "hostbannerGfxUrl": s.server.hostbanner_gfx_url,
            "hostbannerMode": format!("{:?}", s.server.hostbanner_mode),
            "iconId": s.server.icon.0,
            "uptimeMs": s.server.optional_data.as_ref().map(|d| d.uptime.whole_milliseconds().max(0) as u64).unwrap_or(0),
            "pingMs": s.server.connection_data.as_ref().map(|d| d.ping.whole_milliseconds().max(0) as u64).unwrap_or(0),
        });
        emit(json!({
            "type": "snapshot",
            "server": s.server.name,
            "welcome": s.server.welcome_message,
            "serverInfo": server_info,
            "own": s.own_client.0,
            "currentChannel": current,
            "channels": channels,
            "clients": clients,
            "serverGroups": server_groups,
            "channelGroups": channel_groups,
        }));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn identity_roundtrip_keeps_security_level_and_key() {
        let id = Identity::create();
        let restored: Identity =
            serde_json::from_str(&serde_json::to_string(&id).unwrap()).unwrap();
        assert_eq!(restored.key().to_pub(), id.key().to_pub());
        assert_eq!(restored.level(), id.level());
    }
    #[test]
    fn command_utf8_validation_and_event_ownership() {
        let cmd: Command = serde_json::from_str(
            r#"{"op":"audio","microphone":false,"captureWarm":true,"deafened":false,"captureDevice":"MacBook Mic","playbackDevice":"AirPods","micTest":true}"#,
        )
        .unwrap();
        match cmd {
            Command::Audio {
                capture_warm,
                capture_device,
                playback_device,
                mic_test,
                ..
            } => {
                assert!(capture_warm);
                assert_eq!(capture_device, "MacBook Mic");
                assert_eq!(playback_device, "AirPods");
                assert!(mic_test);
            }
            _ => panic!("expected Audio command"),
        }
        emit(json!({"type":"test","text":"你好"}));
        let p = qs_poll();
        let text = unsafe { CStr::from_ptr(p).to_str().unwrap().to_owned() };
        assert!(text.contains("你好"));
        unsafe { qs_free_string(p) };
    }
}
