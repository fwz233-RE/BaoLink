# BaoLink Windows Host Bridge (`BaoLinkBridge.exe`)

Optional lightweight companion daemon for a **Windows** controlled host running official **BaoCode** (`2.0.14+`), providing two OS-level enhancements when paired with **BaoLink**'s Remote Screen view:

1. **WeChat Anti-Misclick Guard**: Streams visible WeChat / Weixin window z-order bounds to BaoLink (TCP port `19877`) so accidental clicks/keys over exposed WeChat regions are intercepted automatically while still allowing overlapping foreground windows to work normally.
2. **Virtual USB Microphone Passthrough**: Accepts 48 kHz mono PCM from BaoLink's microphone toggle and mounts a capture-only UAC 2.0 virtual USB microphone (`BaoLink Microphone`) via `usbip2_ude`, automatically switching Windows default capture endpoints while streaming and restoring the original default microphone upon stop.

## Low-Power Idle Behavior

- When no BaoLink Remote Screen session is active, the bridge stays in low-power idle mode: it skips Win32 window enumeration (`EnumWindows` / DWM) and WeChat process lookups completely, sleeps 1s per tick, and backs off LAN peer probing automatically.
- Only listens on `127.0.0.1:3259` for the local virtual USB driver (no public/LAN listening ports).

## Build & Install (No Visual Studio Required)

Run on the Windows controlled host using the built-in .NET Framework compiler (`csc.exe`):

```powershell
powershell -ExecutionPolicy Bypass -File .\tool\windows_bridge\build_and_install.ps1 -AutoStart -StartNow
```

Optional flags:

- `-AutoStart`: Registers `HKCU\Software\Microsoft\Windows\CurrentVersion\Run\BaoLinkBridge` (can also be toggled anytime from the system tray menu **开机自动启动**).
- `-PeerIps 192.168.x.y`: Saves LAN client IP hints into `%APPDATA%\BaoLink\bridge_peers.txt` (one IP per line).

## CLI Diagnostics

- `BaoLinkBridge.exe --once` — prints a single WeChat window z-order JSON snapshot.
- `BaoLinkBridge.exe --self-test-mic` — runs a 440 Hz loopback self-test verifying virtual USB mic attach, Windows default capture switch, `WAVE_MAPPER` capture, and default mic restoration.
- `BaoLinkBridge.exe --enable-autostart` / `--disable-autostart` — toggles login auto-start.
