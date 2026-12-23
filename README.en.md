<div align="center">

# TSarm

**Native macOS Apple Silicon (arm64) · TeamSpeak 3 Client**

> Built with reference to [Green-hats/QuietSpeak](https://github.com/Green-hats/QuietSpeak), refactored and extended for a refined native voice-chat experience.

[![macOS](https://img.shields.io/badge/macOS-14%2B-303030?logo=apple&logoColor=white)](#quick-start) [![SwiftUI](https://img.shields.io/badge/UI-SwiftUI-007AFF?logo=swift&logoColor=white)](Native/) [![Rust](https://img.shields.io/badge/Core-Rust-6E4C38?logo=rust&logoColor=white)](Core/) [![MIT](https://img.shields.io/badge/License-MIT-1AA84A)](LICENSE)

[简体中文](README.md) · [**English**](README.en.md)

[Features](#features) · [Relation to QuietSpeak](#relation-to-quietspeak) · [Quick Start](#quick-start) · [License](#license)

</div>

---

## Relation to QuietSpeak

**TSarm** references and builds upon [Green-hats/QuietSpeak](https://github.com/Green-hats/QuietSpeak), reusing its Rust / `tsclientlib` TeamSpeak 3 communication stack while refactoring the UI, DSP audio pipeline, media rendering, and macOS integration.

Credit goes to the original QuietSpeak author and the [ReSpeak/tsclientlib](https://github.com/ReSpeak/tsclientlib) community.

## Features

| Capability | Details |
| --- | --- |
| Native UI | Unified SwiftUI + AppKit layout (light / dark / system), floating Liquid Glass voice capsule, flat TSarm icon, fixed-width collapsible sidebar |
| Responsive UX | Standalone opaque Connection & Settings windows (no macOS `.sheet` stutter), auto-centered over the main window, native `List` channel tree and compact chat/log pane |
| Voice & DSP | `nnnoiseless` (RNNoise) noise suppression tuned for quiet speech, independent **MacBook trackpad press suppression** toggle, typing attenuation, echo gate, and ducking |
| Audio Hot-Switch | Automatically reopens input/output streams when headphones are plugged or unplugged without error banners |
| Sound Packs | Auto-detects TS3 built-in and user sound packs (`settings.ini` / `.wav`), imports `.ts3_soundpack` / `.zip` / folders, per-event preview |
| Per-User Volume | Adjust master playback volume (`0%–150%`) when selecting yourself, or per-user local volume (`0%–200%`) and local mute persisted by UID |
| GIF Banners & Avatars | Direct (no-proxy) fetching with TS3 cache reuse and fallback host support; pre-decoded `CALayer` thumbnail playback that pauses when occluded/inactive |
| Local Credentials | Stores identity keys and optional saved passwords in `0600` files under `~/Library/Application Support/TSarm/secrets/` to avoid repeated Keychain prompts on ad-hoc builds |

## Quick Start

Requires macOS 14+ (Apple Silicon `arm64`), Xcode, Rust (`stable`), CMake, and Python 3.9+ to build from source.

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

> Note: TeamSpeak 3 servers require nicknames to be **3–30 characters** long (otherwise the server rejects with `ParameterInvalidSize`).

## License

MIT licensed ([LICENSE](LICENSE)), inheriting and crediting:
- [Green-hats/QuietSpeak](https://github.com/Green-hats/QuietSpeak)
- [ReSpeak/tsclientlib](https://github.com/ReSpeak/tsclientlib)
- [nnnoiseless](https://github.com/jneem/nnnoiseless), CPAL, and Opus / audiopus

See [Vendor](Vendor/README.md) and [THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt). TSarm is not affiliated with TeamSpeak Systems GmbH.
