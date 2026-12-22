# BaoLink Windows Host Bridge (`BaoLinkBridge.exe`)

Lightweight single-file companion daemon (~225 KB) for a **Windows** controlled host running official **BaoCode** (`2.0.14+`), providing two OS-level enhancements alongside **BaoLink**:

1. **Zero-Network Local WeChat Anti-Misclick Guard**: Installs low-level Windows hooks (`WH_MOUSE_LL` / `WH_KEYBOARD_LL`) that intercept **only synthetic/injected** (`LLMHF_INJECTED` / `LLKHF_INJECTED`) mouse clicks/wheel over exposed WeChat / Weixin windows and injected keyboard input while WeChat is foreground. Real physical mouse & keyboard events bypass immediately with zero latency. Because interception runs locally on Windows, it protects WeChat across **LAN, mobile hotspot, relay, and phone remote control** without needing any network connection or relay server. On LAN, it also streams WeChat window z-order bounds to BaoLink (TCP `19877`) for client-side red-box highlights.
2. **Offline One-Click Virtual USB Microphone Driver + LAN Mic Passthrough**: Embeds the untouched Microsoft WHQL-signed open-source `usbip-win2` (GPL-3.0) virtual USB host controller driver (`usbip2_x64.zip`, ~126 KB) directly inside `BaoLinkBridge.exe`. Right-click the tray icon -> **一键安装虚拟麦克风驱动（内置离线包）** to install offline with a single UAC prompt (permanently UAC-free afterward). On the same Wi-Fi / LAN, BaoLink's microphone toggle streams 48 kHz mono PCM to a capture-only UAC 2.0 virtual microphone (`BaoLink Microphone`), automatically switching Windows default capture endpoints while streaming and restoring your original microphone on stop.

## Low-Power Idle Behavior

- When idle (no active LAN BaoLink Remote Screen session): skips Win32 window enumeration (`EnumWindows` / DWM) and process list polling completely (~0.0% idle CPU). Local hooks only inspect PIDs when an **injected** input event actually arrives.
- Listens only on `127.0.0.1:3259` for the local virtual USB driver (no public/LAN listening ports).

## Build & Install (No Visual Studio Required)

Run on the Windows controlled host using the built-in .NET Framework compiler (`csc.exe`):

```powershell
powershell -ExecutionPolicy Bypass -File .\tool\windows_bridge\build_and_install.ps1 -AutoStart -StartNow
```

Optional flags:

- `-InstallDriver`: Runs offline WHQL-signed `usbip-win2` driver installation (one-time UAC).
- `-AutoStart`: Registers `HKCU\Software\Microsoft\Windows\CurrentVersion\Run\BaoLinkBridge` (also toggleable anytime from the tray menu **开机自动启动**).
- `-PeerIps 192.168.x.y`: Saves LAN client IP hints into `%APPDATA%\BaoLink\bridge_peers.txt` (one IP per line).

## CLI Diagnostics

- `BaoLinkBridge.exe --driver-status` — checks whether `usbip2_ude` virtual USB controller is ready and whether the offline driver bundle is embedded.
- `BaoLinkBridge.exe --install-driver` / `--uninstall-driver` — offline install/uninstall of the bundled `usbip-win2` driver.
- `BaoLinkBridge.exe --self-test-guard` — verifies that injected `SendInput` clicks and keystrokes on a protected test window are blocked when enabled and pass through when disabled.
- `BaoLinkBridge.exe --self-test-mic` — runs a 440 Hz loopback self-test verifying virtual USB mic attach, Windows default capture switch, `WAVE_MAPPER` capture, and default mic restoration.
- `BaoLinkBridge.exe --once` — prints a single WeChat window z-order JSON snapshot.
- `BaoLinkBridge.exe --enable-autostart` / `--disable-autostart` — toggles login auto-start.
