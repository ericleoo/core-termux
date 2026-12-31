#!/data/data/com.termux/files/usr/bin/bash

import "@/utils/log"
import "@/utils/colors"
import "@/utils/version"
import "@/utils/uninstall"

LOG_FILE="$CORE_CACHE/install_ai.log"
FREECODE_DATA="$HOME/.local/share/core-termux-data/freecode"
FREECODE_APP="$FREECODE_DATA/app"
FREECODE_ELECTRON_DIR="$FREECODE_DATA/electron"
# Electron 45 dies with SIGTRAP when creating a BrowserWindow inside
# proot-distro Ubuntu on Android (verified 2026-12-30); 39/35/31 work.
# Freecode uses WebContentsView, so it needs Electron >= 30. Pin 39.
FREECODE_ELECTRON_VERSION="39"
FREECODE_REPO="https://releases.freecode.sh/native/desktop-linux"

# Freecode Desktop on Termux:
# Upstream ships only x64 Linux builds (Mac/Windows x64, Ubuntu/Debian x64,
# Arch x64, portable Linux x64). The .deb is an Electron app, so the
# architecture-specific parts are only the Electron/Chromium binary and a
# few native payloads inside resources/:
#
#   1. app.asar + app.asar.unpacked: plain JS, architecture independent.
#   2. @koromix/koffi-linux-x64: swapped for @koromix/koffi-linux-arm64 at
#      the same version (koffi is N-API, so the Electron ABI does not care).
#   3. tools/rg: x64 ripgrep, replaced with Ubuntu arm64 ripgrep.
#   4. engine/opencode.exe: x64 OpenCode, replaced with a wrapper that execs
#      the Termux opencode from core-termux (`core install ai --opencode`).
#   5. @transcribe-cpp/linux-x64-*: dictation only; left in place, it is
#      loaded lazily and simply unavailable on arm64.
#
# The app itself runs under a stock arm64 Electron inside proot-distro
# Ubuntu (glibc), displayed through Termux:X11. FREECODE_HOME is set so the
# Linux self-updater handoff in desktop/boot.cjs is skipped.

_freecode_proot_installed() {
  [[ -d "$PREFIX/var/lib/proot-distro/containers/ubuntu" ]]
}

_freecode_ubuntu() {
  proot-distro login ubuntu -- bash -lc \
    "export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; $1"
}

_freecode_latest_deb() {
  # Prints "<version> <filename>" from the upstream apt Packages index.
  curl -fsSL "$FREECODE_REPO/dists/freecode/main/binary-amd64/Packages.gz" |
    gzip -dc |
    awk '/^Version:/{v=$2} /^Filename:/{f=$2} END{print v, f}'
}

_get_installed_freecode_version() {
  if [[ -f "$FREECODE_DATA/version" ]]; then
    cat "$FREECODE_DATA/version"
  else
    echo ""
    return 1
  fi
}

_freecode_ensure_proot() {
  if ! command -v proot-distro &>/dev/null; then
    pkg install -y proot-distro >>"$LOG_FILE" 2>&1 || return 1
  fi
  if ! _freecode_proot_installed; then
    proot-distro install ubuntu >>"$LOG_FILE" 2>&1 || return 1
  fi
}

_freecode_install_ubuntu_deps() {
  _freecode_ubuntu "export DEBIAN_FRONTEND=noninteractive; \
    apt-get update -qq && apt-get install -y -qq nodejs npm xvfb ripgrep \
    libgtk-3-0t64 libnss3 libasound2t64 libgbm1 libxkbcommon0 libdrm2 \
    libatk-bridge2.0-0t64 libcups2t64 >>/tmp/freecode-apt.log 2>&1"
}

_freecode_download_and_extract() {
  local version="$1" filename="$2"
  local deb="$FREECODE_DATA/freecode.deb"
  mkdir -p "$FREECODE_DATA"
  curl -fL -o "$deb" "$FREECODE_REPO/$filename" >>"$LOG_FILE" 2>&1 || return 1

  rm -rf "$FREECODE_APP.new"
  mkdir -p "$FREECODE_APP.new/resources"
  python3 - "$deb" "$FREECODE_APP.new" <<'PYEOF' >>"$LOG_FILE" 2>&1 || return 1
import sys, tarfile, io, os, shutil
deb, dest = sys.argv[1], sys.argv[2]
with open(deb, 'rb') as f:
    assert f.read(8) == b'!<arch>\n', 'not a .deb'
    data = None
    while True:
        hdr = f.read(60)
        if len(hdr) < 60:
            break
        name = hdr[0:16].decode().strip()
        size = int(hdr[48:58])
        blob = f.read(size)
        if size % 2:
            f.read(1)
        if name.startswith('data.tar'):
            data = blob
            break
assert data, 'data.tar not found in .deb'
tf = tarfile.open(fileobj=io.BytesIO(data))
prefix = './opt/freecode/resources/'
for m in tf.getmembers():
    if not m.name.startswith(prefix) or m.isdir():
        continue
    rel = m.name[len(prefix):]
    if rel.startswith('licenses/'):
        continue
    out = os.path.join(dest, 'resources', rel)
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with tf.extractfile(m) as src, open(out, 'wb') as dst:
        shutil.copyfileobj(src, dst)
    os.chmod(out, m.mode)
print('extracted resources')
PYEOF
  rm -f "$deb"
  echo "$version" >"$FREECODE_APP.new/version"
}

_freecode_swap_native() {
  local unpacked="$FREECODE_APP.new/resources/app.asar.unpacked"
  local koffi_pkg="$unpacked/node_modules/@koromix/koffi-linux-x64/package.json"
  local koffi_version
  koffi_version=$(grep -oE '"version": *"[^"]+"' "$koffi_pkg" | head -1 | cut -d'"' -f4)
  [[ -n "$koffi_version" ]] || koffi_version="3.3.8"

  # koffi: add the arm64 build next to the x64 one; koffi's loader picks by
  # process.platform + process.arch, which is linux/arm64 inside proot.
  local tmp="$FREECODE_DATA/koffi-tmp"
  rm -rf "$tmp" && mkdir -p "$tmp"
  (cd "$tmp" && npm pack "@koromix/koffi-linux-arm64@$koffi_version" --silent >>"$LOG_FILE" 2>&1) || return 1
  mkdir -p "$unpacked/node_modules/@koromix/koffi-linux-arm64"
  tar xzf "$tmp"/koromix-koffi-linux-arm64-*.tgz -C "$tmp" &&
    cp -r "$tmp/package/." "$unpacked/node_modules/@koromix/koffi-linux-arm64/"
  rm -rf "$tmp"

  # ripgrep: use Ubuntu arm64 rg (installed by _freecode_install_ubuntu_deps).
  local ubuntu_rg="$PREFIX/var/lib/proot-distro/containers/ubuntu/rootfs/usr/bin/rg"
  if [[ -x "$ubuntu_rg" ]]; then
    cp "$ubuntu_rg" "$FREECODE_APP.new/resources/tools/rg"
    chmod +x "$FREECODE_APP.new/resources/tools/rg"
  fi

  # engine: upstream bundles x64 OpenCode. Point it at the Termux opencode
  # (musl build patched by core-termux; proot binds $PREFIX at the same path).
  cat >"$FREECODE_APP.new/resources/engine/opencode.exe" <<'EOF'
#!/bin/sh
exec /data/data/com.termux/files/usr/bin/opencode "$@"
EOF
  chmod +x "$FREECODE_APP.new/resources/engine/opencode.exe"
}

_freecode_install_electron() {
  mkdir -p "$FREECODE_ELECTRON_DIR"
  _freecode_ubuntu "cd '$FREECODE_ELECTRON_DIR' && \
    npm init -y >/dev/null 2>&1; \
    npm i 'electron@$FREECODE_ELECTRON_VERSION' --no-audit --no-fund >>/tmp/freecode-npm.log 2>&1"
}

_freecode_create_wrapper() {
  cat >"$PREFIX/bin/freecode" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
# Freecode Desktop launcher for Termux — generated by core-termux
# (\`core install ai --freecode\`). Runs the upstream Electron app under
# arm64 Electron $FREECODE_ELECTRON_VERSION in proot-distro Ubuntu.
#   freecode          open in Termux:X11 (needs the Termux:X11 Android app)
#   freecode --xvfb   headless smoke run under Xvfb (no display)
DATA="$FREECODE_DATA"
ELECTRON="\$DATA/electron/node_modules/electron/dist/electron"
ASAR="\$DATA/app/resources/app.asar"
export FREECODE_HOME="\${FREECODE_HOME:-\$HOME/.freecode}"
mkdir -p "\$FREECODE_HOME" "\$PREFIX/tmp/.X11-unix"

if [[ "\$1" == "--version" ]]; then
  cat "\$DATA/version" 2>/dev/null || echo "unknown"
  exit 0
fi

INNER="export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:\$PREFIX/bin HOME=\$HOME FREECODE_HOME=\$FREECODE_HOME; exec '\$ELECTRON' --no-sandbox --disable-gpu --enable-unsafe-swiftshader '\$ASAR'"

if [[ "\$1" == "--xvfb" ]]; then
  shift
  exec proot-distro login ubuntu -- bash -lc \
    "export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:\$PREFIX/bin HOME=\$HOME FREECODE_HOME=\$FREECODE_HOME; exec xvfb-run -a -s '-screen 0 1280x800x24' '\$ELECTRON' --no-sandbox --disable-gpu --enable-unsafe-swiftshader '\$ASAR' \$*"
fi

if [[ ! -S "\$PREFIX/tmp/.X11-unix/X0" ]]; then
  termux-x11 :0 >/dev/null 2>&1 &
  for _ in \$(seq 1 20); do
    [[ -S "\$PREFIX/tmp/.X11-unix/X0" ]] && break
    sleep 0.5
  done
fi
if [[ ! -S "\$PREFIX/tmp/.X11-unix/X0" ]]; then
  echo "freecode: Termux:X11 display :0 did not come up." >&2
  echo "Install the Termux:X11 Android app, or run: freecode --xvfb" >&2
  exit 1
fi
export DISPLAY=:0
exec proot-distro login ubuntu \
  --bind "\$PREFIX/tmp/.X11-unix:/tmp/.X11-unix" -- bash -lc \
  "export DISPLAY=:0; \$INNER \$*"
EOF
  chmod +x "$PREFIX/bin/freecode"
}

_freecode_install_impl() {
  local latest version filename
  latest=$(_freecode_latest_deb) || return 1
  version=$(echo "$latest" | cut -d' ' -f1)
  filename=$(echo "$latest" | cut -d' ' -f2)
  [[ -n "$version" && -n "$filename" ]] || return 1
  log_info "Freecode Desktop $version (x64 .deb, arm64 Electron port)"

  loading "Provisioning proot-distro Ubuntu" _freecode_ensure_proot || return 1
  loading "Installing Ubuntu dependencies" _freecode_install_ubuntu_deps || return 1
  loading "Downloading Freecode Desktop" _freecode_download_and_extract "$version" "$filename" || return 1
  loading "Swapping native payloads to arm64" _freecode_swap_native || return 1

  rm -rf "$FREECODE_APP.old"
  [[ -d "$FREECODE_APP" ]] && mv "$FREECODE_APP" "$FREECODE_APP.old"
  mv "$FREECODE_APP.new" "$FREECODE_APP"
  rm -rf "$FREECODE_APP.old"
  echo "$version" >"$FREECODE_DATA/version"

  loading "Installing arm64 Electron $FREECODE_ELECTRON_VERSION" _freecode_install_electron || return 1
  _freecode_create_wrapper
  log_success "Freecode Desktop $version installed. Run: freecode"
  log_info "Display needs the Termux:X11 Android app; headless check: freecode --xvfb"
  if ! command -v opencode &>/dev/null; then
    log_warn "Local projects need the engine: core install ai --opencode"
  fi
}

install_freecode() {
  _freecode_install_impl
}

uninstall_freecode() {
  loading "Uninstalling Freecode Desktop" _uninstall_freecode_impl
}

_uninstall_freecode_impl() {
  rm -f "$PREFIX/bin/freecode"
  rm -rf "$FREECODE_DATA"
  log_info "Freecode Desktop removed. Sign-in/projects kept in ~/.freecode"
}

update_freecode() {
  local latest version
  latest=$(_freecode_latest_deb) || return 1
  version=$(echo "$latest" | cut -d' ' -f1)
  if [[ "$version" == "$(_get_installed_freecode_version)" ]]; then
    log_info "Freecode Desktop is already at $version"
    return 0
  fi
  _freecode_install_impl
}

reinstall_freecode() {
  _uninstall_freecode_impl
  _freecode_install_impl
}
