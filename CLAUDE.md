# AGENT

- Reply to the user using their current natural language
- After changing code, run only the tests related to the change. The full test suite is slow and bogs down the machine, so don't run it casually.

## Release & Build Policy

- **No GitHub Actions cloud builds**: Build and publish releases locally without triggering `.github/workflows/release.yml`.
- **Official release targets (v1.0.3+)**:
  - **Linux x86_64 (`amd64`) client**: `BaoLink-<ver>-linux-amd64.deb` and `.tar.gz`, built locally via `flutter build linux --release && sh tool/package_linux_deb.sh`.
  - **Windows controlled-host bridge (`BaoLinkBridge`)**: `BaoLinkBridge-<ver>-windows-x64.exe` (single-file with embedded offline WHQL-signed `usbip-win2` driver) and `.zip`, built locally on Windows via `tool/windows_bridge/build_and_install.ps1` (`csc.exe`).
- **Windows BaoLink client (and Linux ARM64) are NOT prebuilt**: Do not build or promise prebuilt Windows desktop client installers in releases; direct users who need a Windows client to clone the repository and build from source (`dart run tool/build_windows.dart`).
- Keep `pubspec.yaml` (`version:`) and `lib/update/version.dart` (`appVersionString`) synchronized when bumping versions.
