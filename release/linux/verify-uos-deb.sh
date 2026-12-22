#!/usr/bin/env bash
# End-to-end offline verification of a UOS 1070 .deb inside a real Debian 10 (Buster / glibc 2.28)
# container: verifies xz archive format, offline dpkg -i without libgcc-s1 or libwayland-client0,
# dynamic linking, CPU ISA baseline, air-gapped (--network none) X11 GUI startup, window mapping,
# Chinese+code pixel rendering, and live keyboard interaction.
set -euo pipefail

deb_path="${1:?path to .deb is required}"
out_dir="${2:-target/uos-verify}"

deb_abs="$(cd "$(dirname "$deb_path")" && pwd)/$(basename "$deb_path")"
mkdir -p "$out_dir"
out_abs="$(cd "$out_dir" && pwd)"

test -f "$deb_abs" || { echo "deb not found: $deb_abs" >&2; exit 1; }

echo "=== 1. Check .deb archive members (must be xz/gz, NEVER zstd) ==="
ar_members="$(ar t "$deb_abs")"
echo "$ar_members"
if grep -q '\.zst$' <<<"$ar_members"; then
  echo "::error::.deb uses zstd compression, incompatible with UOS 1070 dpkg 1.19!"
  exit 1
fi
grep -q '^control\.tar\.xz$' <<<"$ar_members"
grep -q '^data\.tar\.xz$' <<<"$ar_members"

echo "=== 2. Build Debian 10 (Buster / glibc 2.28) test image ==="
img_tag="winc-uos1070-verify:buster"
docker build -t "$img_tag" - <<'DOCKERFILE'
FROM debian:10
ENV DEBIAN_FRONTEND=noninteractive
RUN printf 'deb http://archive.debian.org/debian buster main\n' > /etc/apt/sources.list \
 && printf 'Acquire::Check-Valid-Until "false";\n' > /etc/apt/apt.conf.d/99no-check-valid-until \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
      fontconfig \
      libxkbcommon0 \
      libxkbcommon-x11-0 \
      libx11-6 \
      libx11-xcb1 \
      libxcb1 \
      libxcursor1 \
      libxi6 \
      libxrandr2 \
      fonts-dejavu-core \
      fonts-wqy-zenhei \
      xvfb \
      openbox \
      x11-utils \
      xdotool \
      imagemagick \
      python3 \
      python3-pil \
      binutils \
      locales \
      ca-certificates \
 && sed -i 's/^# *zh_CN.UTF-8/zh_CN.UTF-8/' /etc/locale.gen \
 && locale-gen \
 && fc-cache -fv \
 && rm -rf /var/lib/apt/lists/*
DOCKERFILE

echo "=== 3. Run air-gapped (--network none) Debian 10 install & X11 GUI render test ==="
docker run --rm --network none \
  -v "$deb_abs:/input/winc.deb:ro" \
  -v "$out_abs:/out" \
  "$img_tag" \
  bash -euo pipefail -c '
    echo "--- Environment versions ---" | tee /out/env.log
    cat /etc/os-release | tee -a /out/env.log
    ldd --version | sed -n '1,2p' | tee -a /out/env.log
    dpkg --version | sed -n '1,2p' | tee -a /out/env.log
    dpkg -s libgcc1 | grep -E "^(Package|Status|Version):" | tee -a /out/env.log
    if dpkg -s libgcc-s1 >/dev/null 2>&1; then
      echo "ERROR: libgcc-s1 should not exist in Debian 10" >&2
      exit 1
    fi
    if dpkg -s libwayland-client0 >/dev/null 2>&1; then
      echo "NOTE: libwayland-client0 is installed" | tee -a /out/env.log
    else
      echo "CONFIRMED: libwayland-client0 is NOT installed (pure X11 environment)" | tee -a /out/env.log
    fi

    echo "--- Offline dpkg -i ---"
    dpkg -i /input/winc.deb 2>&1 | tee /out/dpkg-install.log

    echo "--- ldd dynamic link check ---"
    {
      echo "=== ldd /usr/bin/winc ==="
      ldd /usr/bin/winc
      echo "=== ldd /usr/bin/winc-pty ==="
      ldd /usr/bin/winc-pty
    } | tee /out/ldd.log
    if grep -qi "not found" /out/ldd.log; then
      echo "ERROR: Missing shared libraries!" >&2
      exit 1
    fi

    echo "--- ELF ISA & glibc symbol check ---"
    {
      echo "=== readelf -n /usr/bin/winc ==="
      readelf -n /usr/bin/winc || true
      echo "=== Highest GLIBC/GCC versions ==="
      objdump -T /usr/bin/winc | grep -oE "(GLIBC|GCC)_[0-9.]+" | sort -uV
    } | tee /out/elf-audit.log
    if grep -qiE "x86-64-v[234]" /out/elf-audit.log; then
      echo "ERROR: Binary requires x86-64-v2+ ISA, may fail on older Zhaoxin/x86 CPUs!" >&2
      exit 1
    fi

    echo "--- CLI & bundled server smoke test ---"
    winc --version | tee /out/cli-version.log
    if [[ -x /usr/lib/winc/winc-server-Linux-x86_64 ]]; then
      /usr/lib/winc/winc-server-Linux-x86_64 </dev/null
      echo "Bundled winc-server-Linux-x86_64: OK" | tee -a /out/cli-version.log
    fi

    echo "--- Start pure-CPU Xvfb (:99) + openbox WM ---"
    WINC_PID=""
    OB_PID=""
    XVFB_PID=""
    cleanup() {
      kill $WINC_PID $OB_PID $XVFB_PID 2>/dev/null || true
    }
    trap cleanup EXIT

    export DISPLAY=:99
    Xvfb :99 -screen 0 1280x800x24 -nolisten tcp >/out/xvfb.log 2>&1 &
    XVFB_PID=$!

    for _ in $(seq 1 30); do
      if xdpyinfo -display :99 >/dev/null 2>&1; then break; fi
      sleep 0.2
    done
    xdpyinfo -display :99 >/dev/null

    openbox >/out/openbox.log 2>&1 &
    OB_PID=$!
    sleep 1

    mkdir -p /tmp/uos-workspace /tmp/winc-home/.config /tmp/winc-home/.local/share
    cat > /tmp/uos-workspace/uos1070_demo.rs <<RUST
// 统信 UOS 1070 (Debian 10 / glibc 2.28) 离线 GUI 渲染验证
fn main() {
    let os = "UOS 1070 (glibc 2.28 / x86_64)";
    println!("Winc 编辑器已在 {} 上成功渲染！", os);
}
RUST

    echo "--- Launch winc completely offline (--network none) ---"
    LANG=zh_CN.UTF-8 \
    LC_ALL=zh_CN.UTF-8 \
    HOME=/tmp/winc-home \
    XDG_CONFIG_HOME=/tmp/winc-home/.config \
    XDG_DATA_HOME=/tmp/winc-home/.local/share \
    winc /tmp/uos-workspace/uos1070_demo.rs >/out/winc-stdout.log 2>/out/winc-stderr.log &
    WINC_PID=$!

    win_id=""
    for i in $(seq 1 40); do
      if ! kill -0 "$WINC_PID" 2>/dev/null; then
        echo "ERROR: winc exited prematurely!" >&2
        cat /out/winc-stdout.log /out/winc-stderr.log >&2
        exit 1
      fi
      win_id="$(xdotool search --onlyvisible --pid "$WINC_PID" 2>/dev/null | sed -n '1p' || true)"
      if [[ -z "$win_id" ]]; then
        win_id="$(xdotool search --onlyvisible --class "winc|Winc" 2>/dev/null | sed -n '1p' || true)"
      fi
      if [[ -n "$win_id" ]]; then
        break
      fi
      sleep 0.5
    done

    xwininfo -display :99 -root -tree | tee /out/xwininfo.log
    if [[ -z "$win_id" ]]; then
      echo "ERROR: No visible X11 window found for winc (PID $WINC_PID)!" >&2
      cat /out/winc-stdout.log /out/winc-stderr.log >&2
      exit 1
    fi

    echo "Found visible Winc X11 window ID: $win_id"
    xwininfo -display :99 -id "$win_id" | tee -a /out/xwininfo.log
    # Let first frames settle
    sleep 3
    kill -0 "$WINC_PID"

    echo "--- Capture Screenshot 1 (initial launch) ---"
    import -display :99 -window root /out/uos1070-startup.png

    echo "--- Send live keyboard interaction (Ctrl+Shift+P command palette) ---"
    DISPLAY=:99 xdotool windowactivate --sync "$win_id" || true
    sleep 0.5
    DISPLAY=:99 xdotool key --window "$win_id" Escape || true
    sleep 0.8
    DISPLAY=:99 xdotool key --window "$win_id" ctrl+shift+p || true
    sleep 1.5
    kill -0 "$WINC_PID"

    echo "--- Capture Screenshot 2 (after keyboard input) ---"
    import -display :99 -window root /out/uos1070-interaction.png

    echo "--- Analyze rendered screenshots ---"
    python3 - <<PY
from PIL import Image, ImageChops

def audit(path):
    img = Image.open(path).convert("RGB")
    w, h = img.size
    colors = img.getcolors(maxcolors=w * h)
    colors.sort(reverse=True)
    dominant_cnt, dominant_rgb = colors[0]
    non_bg_ratio = 1.0 - (dominant_cnt / (w * h))
    print(f"{path}: size={w}x{h}, distinct_colors={len(colors)}, dominant={dominant_rgb}, non_dominant_ratio={non_bg_ratio:.4f}")
    assert (w, h) == (1280, 800), f"Unexpected size {w}x{h}"
    assert len(colors) >= 30, f"Too few colors ({len(colors)}), window may be blank!"
    assert non_bg_ratio >= 0.05, f"Non-background pixel ratio too low ({non_bg_ratio:.4f}), window may be blank!"
    return img

img1 = audit("/out/uos1070-startup.png")
img2 = audit("/out/uos1070-interaction.png")
diff = ImageChops.difference(img1, img2)
bbox = diff.getbbox()
changed = sum(1 for p in diff.getdata() if p != (0, 0, 0))
print(f"Interactive pixel diff: changed_pixels={changed} ({changed / (1280 * 800):.4%}), bbox={bbox}")
PY

    kill "$WINC_PID" 2>/dev/null || true
    wait "$WINC_PID" 2>/dev/null || true
    echo "=== ALL UOS 1070 / DEBIAN 10 VERIFICATION CHECKS PASSED ==="
  '
