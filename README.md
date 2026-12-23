<div align="center">

# TSarm

**原生 macOS Apple Silicon (arm64) · TeamSpeak 3 客户端**

> 本项目参考并基于 [Green-hats/QuietSpeak](https://github.com/Green-hats/QuietSpeak) 的 TS3 通信与底层架构进行重构与功能扩展。

[![macOS](https://img.shields.io/badge/macOS-14%2B-303030?logo=apple&logoColor=white)](#快速开始) [![SwiftUI](https://img.shields.io/badge/UI-SwiftUI-007AFF?logo=swift&logoColor=white)](Native/) [![Rust](https://img.shields.io/badge/Core-Rust-6E4C38?logo=rust&logoColor=white)](Core/) [![MIT](https://img.shields.io/badge/License-MIT-1AA84A)](LICENSE)

[**简体中文**](README.md) · [English](README.en.md)

[核心特性](#核心特性) · [与 QuietSpeak 的关系](#与-quietspeak-的关系) · [快速开始](#快速开始) · [开发与构建](#开发与构建) · [许可声明](#许可声明)

</div>

---

## 与 QuietSpeak 的关系

**TSarm** 参考了开源项目 [Green-hats/QuietSpeak（轻语）](https://github.com/Green-hats/QuietSpeak)，复用并改造了其基于 Rust / `tsclientlib` 的 TeamSpeak 3 通信核心，在此基础上对**界面交互、音频处理链路、媒体渲染和 macOS 原生体验**进行了重构，打造更贴合日常开黑需求的 Apple Silicon 原生 TS3 客户端。

感谢 QuietSpeak 原作者及 [ReSpeak/tsclientlib](https://github.com/ReSpeak/tsclientlib) 社区的工作。

## 核心特性

| 能力 | 说明 |
| --- | --- |
| 原生界面与视觉 | SwiftUI + AppKit 三栏一体化布局（浅色 / 深色 / 跟随系统）、悬浮 Liquid Glass 语音胶囊、自定义扁平 TSarm 图标、固定窗口尺寸侧栏切换 |
| 流畅交互 | 独立非透明连接与设置窗口（无 macOS `.sheet` 卡顿）、弹窗自动居中主窗口、原生 `List` 频道树与消息/日志面板 |
| 语音与降噪 | `nnnoiseless`（RNNoise 神经网络降噪，适配夜间轻声说话）、可独立开关的 **MacBook 触控板按压抑制**、打字抑制、回声门控与自动压低播放音量（Ducking） |
| 设备热切换 | 插拔耳机或切换默认输入/输出设备时自动重开音频流，不再弹出 `default output device changed` 报错 |
| 语音包 | 自动扫描 TS3 内置及用户语音包，兼容 `settings.ini` / `.wav`，支持导入 `.ts3_soundpack` / `.zip` / 文件夹与逐项试听 |
| 音量与成员 | 选中自己调节总播放音量（`0%–150%`），选中别人调节对方独立本地音量（`0%–200%`）与本地静音，按 UID 持久化 |
| GIF 横幅与头像 | 直连（不走系统代理）拉取服务器横幅与头像，复用 TS3 缓存并支持域名回退；后台一次性预解码成缩略 `CGImage` 由 `CALayer` 播放，失焦/遮挡自动暂停 |
| 本地凭据 | 身份密钥与可选服务器密码以 `0600` 权限保存在 `~/Library/Application Support/TSarm/secrets/`，避免本地自签重编反复触发钥匙串密码弹窗 |

## 快速开始

### 环境要求
- macOS 14+（主要面向 Apple Silicon `arm64`）
- 自行构建需要：Xcode（含 SwiftUIMacros）、Rust（`stable`）、CMake、Python 3.9+

### 本地构建

```bash
git clone https://github.com/Urutoramarin2000/TSarm.git
cd TSarm
export PROJECT_ROOT="$(pwd)"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export RUSTUP_TOOLCHAIN=stable
source Scripts/environment.sh

cargo build --manifest-path Core/Cargo.toml --release --locked
xcrun swiftc -parse-as-library -swift-version 5 -O -module-cache-path "$BUILD_ROOT/swift-cache" \
  -target "$MAC_ARCH-apple-macosx14.0" Native/*.swift \
  "$CARGO_TARGET_DIR/release/libquietspeak_core.a" \
  -framework SwiftUI -framework AppKit -framework AVFoundation -framework Security \
  -framework CoreAudio -framework AudioToolbox -framework CoreFoundation -framework SystemConfiguration \
  -framework CryptoKit -framework ImageIO -framework QuartzCore \
  -lresolv -o dist/TSarm.app/Contents/MacOS/TSarm
```

> 首次使用注意：TeamSpeak 3 服务器要求昵称长度为 **3–30 个字符**（否则会返回 `ParameterInvalidSize`）。

### 使用小贴士
- **触发方式**：支持按键说话（`⌥ Option` 或底部按住按钮）、持续说话、语音激活（自动检测人声 / 手动分贝阈值）。
- **语音包**：打开「设置 → 语音包」即可切换或导入 `.ts3_soundpack`。
- **快捷键**：`⌘K` 连接服务器 · `⌘,` 打开设置 · `⌘⇧2` 切换频道列表 · `⌘⇧M` 麦克风 · `⌘⇧D` 耳机静音。

## 开发与构建

```bash
cargo test --manifest-path Core/Cargo.toml --release
python3 Scripts/verify-app.py dist/TSarm.app --arch arm64
```

架构说明：Swift 负责原生界面、窗口管理、语音包播放与 `CALayer` GIF 渲染；Rust / Tokio 负责 TS3 协议、Opus 编解码、CPAL 音频与 RNNoise DSP 处理，通过 C ABI 与 Swift 通信。

## 许可声明

自有及重构代码延续 [MIT 许可证](LICENSE)。
- 参考项目：[Green-hats/QuietSpeak](https://github.com/Green-hats/QuietSpeak)
- TS3 协议库：[ReSpeak/tsclientlib](https://github.com/ReSpeak/tsclientlib)
- 音频与降噪：CPAL、Opus / audiopus、[nnnoiseless](https://github.com/jneem/nnnoiseless)

第三方来源及补丁见 [Vendor](Vendor/README.md)，完整许可见 [第三方声明](THIRD_PARTY_NOTICES.txt)。TSarm 与 TeamSpeak 官方产品无隶属关系。
