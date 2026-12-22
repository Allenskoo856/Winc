#!/usr/bin/env bash
# Package a UOS 1070 (Debian 10 Buster / glibc 2.28 / dpkg 1.19) compatible .deb installer.
set -euo pipefail

target="${1:-x86_64-unknown-linux-gnu}"
root="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$root"

source release/linux/target.sh
source release/linux/baseline.env

version="$(tr -d '[:space:]' < VERSION)"
deb_version="$(printf '%s' "$version" | tr '-' '~')"
release_dir="$root/target/$target/release"
bundle="$release_dir/bundle"
out_dir="$bundle/uos-deb"
stem="Winc-${version}-uos1070-${platform}"

test -x "$release_dir/winc" || { echo "missing $release_dir/winc" >&2; exit 1; }
test -x "$release_dir/winc-pty" || { echo "missing $release_dir/winc-pty" >&2; exit 1; }
test -f "$bundle/icons/winc.png" || { echo "missing $bundle/icons/winc.png" >&2; exit 1; }

workdir="$(mktemp -d)"
trap 'rm -rf "$workdir"' EXIT

deb="$workdir/deb"
mkdir -p \
  "$deb/DEBIAN" \
  "$deb/usr/bin" \
  "$deb/usr/share/applications" \
  "$deb/usr/share/icons/hicolor/256x256/apps" \
  "$deb/usr/share/doc/winc" \
  "$out_dir"

install -m755 "$release_dir/winc" "$release_dir/winc-pty" "$deb/usr/bin/"
install -m644 "$bundle/icons/winc.png" "$deb/usr/share/icons/hicolor/256x256/apps/winc.png"
install -m644 release/linux/winc.desktop "$deb/usr/share/applications/winc.desktop"
install -m644 release/linux/winc-url-handler.desktop "$deb/usr/share/applications/winc-url-handler.desktop"
desktop-file-validate "$deb/usr/share/applications/winc.desktop"
desktop-file-validate "$deb/usr/share/applications/winc-url-handler.desktop"

install -Dm644 release/linux/winc.xml "$deb/usr/share/mime/packages/winc.xml"
install -Dm644 crates/winc-app/assets/file-icons/project.svg \
  "$deb/usr/share/icons/hicolor/scalable/mimetypes/application-x-winc-project.svg"
install -Dm644 release/linux/file-manager/winc-open-file.desktop \
  release/linux/file-manager/winc-open-folder.desktop \
  -t "$deb/usr/share/kio/servicemenus"
install -Dm644 release/linux/file-manager/*.nemo_action -t "$deb/usr/share/nemo/actions"
install -m644 LICENSE NOTICE "$deb/usr/share/doc/winc/"

# Bundle static musl Linux remote servers for offline intranet SSH usage.
if [[ -d "$root/target/remote-server" ]]; then
  shopt -s nullglob
  servers=("$root"/target/remote-server/winc-server-Linux-*)
  if ((${#servers[@]} > 0)); then
    mkdir -p "$deb/usr/lib/winc"
    install -m755 "${servers[@]}" "$deb/usr/lib/winc/"
  fi
fi

# UOS 1070 (Debian 10 Buster) specifics:
# 1. Uses libgcc1 instead of Debian 11+'s libgcc-s1 -> declare "libgcc-s1 | libgcc1".
# 2. Runs X11 (DDE/KWin) by default; libwayland-client0 is loaded via dlopen only under Wayland,
#    so keep it in Recommends to avoid unnecessary unmet dependencies on offline X11 machines.
# 3. dpkg 1.19 does not support zstd -> explicitly pack with -Zxz.
cat > "$deb/DEBIAN/control" <<EOF
Package: winc
Version: $deb_version
Section: editors
Priority: optional
Architecture: $deb_arch
Maintainer: DEEIX-AI (UOS 1070 build) <41963680+Noxiven@users.noreply.github.com>
Homepage: https://winc.si
Depends: libc6 (>= $GLIBC_FLOOR), libgcc-s1 | libgcc1, fontconfig, libxkbcommon0, libxkbcommon-x11-0, libx11-6, libx11-xcb1, libxcb1, libxcursor1, libxi6, libxrandr2
Recommends: fonts-dejavu-core, poppler-utils, libwayland-client0, xdg-desktop-portal, xdg-desktop-portal-gtk
Description: A lighter, faster desktop code editor (UOS 1070 / glibc 2.28 compatible)
 A native Rust editor with its own CPU rendering engine, Git integration and terminal.
 Packaged with xz compression and Debian 10 / UOS 1070 compatible dependencies.
EOF

out_deb="$out_dir/$stem.deb"
dpkg-deb -Zxz --root-owner-group --build "$deb" "$out_deb"

(cd "$out_dir" && sha256sum "$(basename "$out_deb")" > "$(basename "$out_deb").sha256")
echo "Built UOS 1070 deb: $out_deb"
ar t "$out_deb"
dpkg-deb --info "$out_deb"
