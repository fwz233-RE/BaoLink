<div align="center">
  <img src="assets/branding/app_icon.svg" width="96" height="96" alt="BaoLink Icon" />
  <h1>BaoLink</h1>
  <p><b>Native Cross-Platform Remote Desktop & AI Agent Companion Workbench for <a href="https://github.com/baocode-dev/baocode">BaoCode</a></b></p>
  <p>
    <a href="README.md">简体中文</a> · <b>English</b>
  </p>
  <p>
    <a href="https://github.com/fwz233-RE/BaoLink/releases"><img src="https://img.shields.io/github/v/release/fwz233-RE/BaoLink?style=flat-square&color=1B6EF3" alt="GitHub Release" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPLv3-00838F?style=flat-square" alt="License: GPL-3.0" /></a>
    <img src="https://img.shields.io/badge/Releases-Linux%20x86__64%20%7C%20Win%20Bridge%20x64-0842A0?style=flat-square" alt="Releases" />
    <img src="https://img.shields.io/badge/Protocol-baocode%2Flink%2F2-2563EB?style=flat-square" alt="Protocol" />
  </p>
</div>

---

**BaoLink** is a dedicated native desktop-to-desktop remote companion client built on [BaoCode](https://github.com/baocode-dev/baocode). While your primary workstation runs BaoCode, BaoLink lets you take full control of all remote AI agent sessions, codebases, and live H.264 desktop screens from another **Windows PC**, **Linux x86_64 laptop**, or **Linux ARM64 SBC / device** over sub-millisecond LAN TCP or NAT-traversing Iroh QUIC P2P.

<p align="center">
  <img src="assets/branding/workbench_preview.png" width="96%" alt="BaoLink Live Remote AI Workbench Preview" />
</p>

## Key Features

- **Dual-Path Encrypted Connectivity (`baocode/link/2`)**
  - Automatic `_baocode._tcp` LAN discovery for ultra-low-latency direct TCP connections, with seamless fallback to Rust `iroh` QUIC P2P NAT traversal across networks.
  - Ed25519 cryptographic identity with `baocode://pair?...` URI pairing, 6-digit LAN pairing code, or direct `IP:Port + Device ID` connection, plus live transport & RTT indicators in the header bar.
- **Full Remote AI Agent Workbench**
  - Live synchronization of remote projects, pinned threads, streaming responses, reasoning traces, subagents, model/effort pickers, interactive tool approvals, image clipboard copy/paste, and streaming background terminal output (`baolink-task-output://`).
- **Rate-Limit-Safe Passive Quota Sync**
  - 100% aligned with BaoCode's official 5-minute cooldown protection (`force: false`): zero background polling requests—quota updates arrive passively from the remote host's `open` and `session` events, with on-demand manual refresh when clicked.
- **Low-Latency H.264 Remote Screen & Virtual Display (`bao_screen`)**
  - Built-in H.264 screen streaming over `screenStream` (OpenH264 / MediaFoundation), compact icon-only toolbar toggles (HID control, WeChat anti-touch guard, and real-time 48 kHz microphone audio passthrough to the host PC), multi-monitor switching, and bidirectional clipboard sync.
- **Zero-SSH Remote File Tree & Diff Viewer (`LinkProjectHost`)**
  - Browse remote project files, inspect syntax-highlighted code and side-by-side Monaco Git diffs, preview images, and perform remote file CRUD operations directly over `baocode/link/2`.

## Downloads

Grab the latest prebuilt binaries from [**GitHub Releases**](https://github.com/fwz233-RE/BaoLink/releases):

| Platform | Architecture | Packages | Notes |
| --- | --- | --- | --- |
| **Linux Client** | `x86_64` (`amd64`) | `BaoLink-*-linux-amd64.deb`<br>`BaoLink-*-linux-amd64.tar.gz` | Official prebuilt releases for Ubuntu 20.04+, Debian 11+, Mint, Pop!_OS (`glibc >= 2.31`) |
| **Windows Host Bridge** | `x86_64` | `BaoLinkBridge-*-windows-x64.exe`<br>`BaoLinkBridge-*-windows-x64.zip` | Optional lightweight single-file companion for a Windows host running official BaoCode (local zero-network WeChat guard + embedded offline WHQL-signed `usbip-win2` mic driver) |
| **Windows Client / Linux ARM64** | `x86_64` / `aarch64` | Build from source | Prebuilt Windows client (and Linux ARM64) binaries are currently not published starting with `v1.0.3`; please clone the repository and build from source below |

## Building from Source

```bash
flutter pub get
flutter analyze
flutter test test/link_client/

# Linux (x86_64 or ARM64)
flutter build linux --release
sh tool/package_linux_deb.sh

# Windows (x64)
dart run tool/build_windows.dart
```

## License & Attribution

BaoLink is derived from [**baocode-dev/baocode**](https://github.com/baocode-dev/baocode) and distributed under the [**GNU General Public License v3.0 (GPL-3.0)**](LICENSE). Individual workspace packages under `packages/` carry their own permissive licenses as noted in their directories.
