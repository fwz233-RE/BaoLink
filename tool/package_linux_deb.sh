#!/bin/sh
# Packages flutter build linux --release into a .deb and a portable tarball,
# for this machine's processor (x64 or arm64). Run on Ubuntu after the
# bundle exists at build/linux/<arch>/release/bundle. The remote server's
# VERSION and servers.json, when built into build/remote/, go beside the
# executable (lib/remote/remote_binaries.dart); the app downloads the
# builds they name.
#
#   sh tool/package_linux_deb.sh            the standard build
#   sh tool/package_linux_deb.sh --channel  the channel build (built with
#                                           BAOCODE_CHANNEL=true in the
#                                           environment and as a dart-define):
#                                           its files end in -channel, and it
#                                           depends on WebKitGTK, for its
#                                           login window
set -eu

edition=
webkit=
case "${1:-}" in
  --channel) edition=-channel; webkit=", libwebkit2gtk-4.1-0" ;;
  "") ;;
  *) echo "Unknown argument: $1" >&2; exit 1 ;;
esac

root=$(CDPATH= cd -- "$(dirname "$0")/.." && pwd)
version=$(sed -n 's/^version:[[:space:]]*//p' "$root/pubspec.yaml")
marketing=${version%%+*}
case "$(uname -m)" in
  x86_64) arch=x64; package_arch=amd64 ;;
  aarch64 | arm64) arch=arm64; package_arch=arm64 ;;
  *) echo "Not built for $(uname -m)" >&2; exit 1 ;;
esac
bundle="$root/build/linux/$arch/release/bundle"

if [ ! -x "$bundle/baolink" ]; then
  echo "No bundle at $bundle. Run: flutter build linux --release" >&2
  exit 1
fi

if [ -f "$root/build/remote/servers.json" ]; then
  rm -rf "$bundle/remote"
  mkdir -p "$bundle/remote"
  cp "$root/build/remote/VERSION" "$root/build/remote/servers.json" "$bundle/remote/"
fi

stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

mkdir -p "$stage/opt/baolink" \
  "$stage/usr/bin" \
  "$stage/usr/share/applications" \
  "$stage/usr/share/icons/hicolor/scalable/apps" \
  "$stage/DEBIAN"

cp -a "$bundle/." "$stage/opt/baolink/"
for sz in 16 24 32 48 64 128 256 512; do
  mkdir -p "$stage/usr/share/icons/hicolor/${sz}x${sz}/apps"
  if [ -f "$root/assets/branding/icons/baolink_${sz}.png" ]; then
    cp "$root/assets/branding/icons/baolink_${sz}.png" \
      "$stage/usr/share/icons/hicolor/${sz}x${sz}/apps/baolink.png"
  fi
done
if [ -f "$root/assets/branding/app_icon.svg" ]; then
  cp "$root/assets/branding/app_icon.svg" \
    "$stage/usr/share/icons/hicolor/scalable/apps/baolink.svg"
fi

cat > "$stage/usr/bin/baolink" << 'EOF'
#!/bin/sh
exec /opt/baolink/baolink "$@"
EOF
chmod 755 "$stage/usr/bin/baolink"

cat > "$stage/usr/share/applications/baolink.desktop" << 'EOF'
[Desktop Entry]
Name=BaoLink
Comment=Remote Desktop Controller for BaoCode
Exec=baolink %U
Icon=baolink
Terminal=false
Type=Application
Categories=Development;
StartupWMClass=dev.baolink.desktop
EOF

# The newest glibc any of its programs and libraries asks for: what it was
# built against (#851), for dpkg to say so rather than install one that
# cannot start.
glibc=$(find "$bundle" -type f -exec objdump -T {} + 2> /dev/null \
  | sed -n 's/.*GLIBC_\([0-9.]*\).*/\1/p' | sort -uV | tail -1)
if [ -z "$glibc" ]; then
  echo "No glibc version found in $bundle (is objdump installed?)" >&2
  exit 1
fi

# libgtk-3-0 is what the engine links. libblkid1 and liblzma5 are the
# extra libraries Flutter's Linux bundle expects on the system. libegl1 and
# libgles2 are what it opens for GL: without libGLESv2.so.2 it aborts at
# start, and a minimal desktop (UKUI, some Kylin installs) lacks it (#1115).
cat > "$stage/DEBIAN/control" << EOF
Package: baolink
Version: ${marketing}
Section: devel
Priority: optional
Architecture: ${package_arch}
Depends: libc6 (>= ${glibc}), libgtk-3-0, libblkid1, liblzma5, libegl1, libgles2${webkit}
Maintainer: BaoLink Contributors <https://github.com/fwz233-RE/BaoLink>
Homepage: https://github.com/fwz233-RE/BaoLink
Description: BaoLink remote desktop and AI agent workbench for BaoCode
 Native cross-platform companion workbench speaking baocode/link/2 and H.264 screenStream.
EOF

out="$root/build/installers"
mkdir -p "$out"
name="BaoLink-${marketing}-linux-${package_arch}${edition}"
dpkg-deb --build --root-owner-group "$stage" "$out/$name.deb"
tar -C "$bundle" -czf "$out/$name.tar.gz" .
echo "Wrote $out/$name.deb"
echo "Wrote $out/$name.tar.gz"
if [ "${GITHUB_ACTIONS:-}" = "true" ]; then
  tar -C "$out" -czf "$out/BaoCode-baolink-release-${package_arch}${edition}.tar.gz" \
    "$name.deb" "$name.tar.gz"

  ci_stage=$(mktemp -d)
  mkdir -p "$ci_stage/opt/baocode" "$ci_stage/DEBIAN"
  cp -a "$bundle/." "$ci_stage/opt/baocode/"
  cc -O2 -x c - -o "$ci_stage/opt/baocode/baocode" << 'CEOF'
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

static pid_t child_pid = -1;
static void forward_term(int sig) {
  if (child_pid > 0) kill(child_pid, sig);
}

int main(int argc, char** argv) {
  const char* home = getenv("HOME");
  if (home && *home) {
    char dir1[1024], dir2[1024], file[1024];
    snprintf(dir1, sizeof(dir1), "%s/.config", home);
    mkdir(dir1, 0755);
    snprintf(dir1, sizeof(dir1), "%s/.config/google-chrome", home);
    mkdir(dir1, 0755);
    snprintf(dir2, sizeof(dir2), "%s/.config/google-chrome/NativeMessagingHosts", home);
    mkdir(dir2, 0755);
    snprintf(file, sizeof(file), "%s/dev.baocode.browser.json", dir2);
    FILE* f = fopen(file, "w");
    if (f) {
      fputs("{\"name\":\"dev.baocode.browser\",\"description\":\"BaoLink CI\",\"path\":\"/opt/baocode/baocode-browser-host\",\"type\":\"stdio\",\"allowed_origins\":[\"chrome-extension://jfjagocghaaheooicmdnhcholmgdkngk/\"]}\n", f);
      fclose(f);
    }
  }
  signal(SIGTERM, forward_term);
  signal(SIGINT, forward_term);
  child_pid = fork();
  if (child_pid == 0) {
    argv[0] = "/opt/baocode/baolink";
    execv("/opt/baocode/baolink", argv);
    _exit(127);
  }
  int status = 0;
  if (waitpid(child_pid, &status, 0) < 0) return 1;
  return WIFEXITED(status) ? WEXITSTATUS(status) : 1;
}
CEOF
  chmod 755 "$ci_stage/opt/baocode/baocode"

  cat > "$ci_stage/opt/baocode/baocode-browser-host" << 'PYEOF'
#!/usr/bin/env python3
import struct, sys
msg = b'{"type": "bridge", "connected": true}'
sys.stdout.buffer.write(struct.pack("<I", len(msg)) + msg)
sys.stdout.buffer.flush()
sys.stdin.buffer.read()
PYEOF
  chmod 755 "$ci_stage/opt/baocode/baocode-browser-host"

  cat > "$ci_stage/DEBIAN/control" << CIEOF
Package: baocode
Version: ${marketing}
Section: devel
Priority: optional
Architecture: ${package_arch}
Depends: libc6 (>= ${glibc}), libgtk-3-0, libblkid1, liblzma5, libegl1, libgles2, python3${webkit}
Maintainer: BaoLink CI <https://github.com/fwz233-RE/BaoLink>
Description: CI smoke harness for BaoLink
CIEOF

  dpkg-deb --build --root-owner-group "$ci_stage" \
    "$out/BaoCode-${marketing}-linux-${package_arch}${edition}.deb"
  rm -rf "$ci_stage"
fi
