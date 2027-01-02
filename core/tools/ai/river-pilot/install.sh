#!/data/data/com.termux/files/usr/bin/bash

import "@/utils/log"
import "@/utils/colors"
import "@/utils/version"
import "@/utils/uninstall"
import "@/utils/walkie"

LOG_FILE="$CORE_CACHE/install_ai.log"
RIVER_PILOT_DATA_DIR="$HOME/.local/share/core-termux-data/river-pilot"
RIVER_PILOT_STAGE_DIR="$RIVER_PILOT_DATA_DIR.new"
RIVER_PILOT_OLD_DIR="$RIVER_PILOT_DATA_DIR.old"
RIVER_PILOT_BIN="$RIVER_PILOT_DATA_DIR/river-pilot-daemon"
RIVER_PILOT_SHIM_PATH="$PREFIX/lib/river-pilot-shim.so"

# River Pilot on Termux:
# - The official Linux daemon is a glibc ELF executable with the interpreter
#   /lib/ld-linux-aarch64.so.1. Termux has no /lib loader or /usr/bin/env, so
#   install the release tarball under core-termux-data, patch its PT_INTERP to
#   Termux's glibc loader, and expose bash wrappers in $PREFIX/bin.
# - The wrapper clears Termux's bionic LD_PRELOAD/LD_LIBRARY_PATH before exec:
#   the glibc loader rejects libtermux-exec-ld-preload.so as an invalid ELF.
# - There is no systemd on Termux, so the daemon is started explicitly with
#   `river-pilot-daemon start`; `river-pilot` runs the daemon's `cli` mode.
# - Config and threads live in ~/.config/river-pilot, ~/.local/share/river-pilot
#   and ~/.local/state/river-pilot, outside the package directory, so updates
#   and reinstalls preserve sign-in and history.
_RIVER_PILOT_ARCH=""
_RIVER_PILOT_LOADER=""
_RIVER_PILOT_TARGET_TRIPLE=""

_river_pilot_set_arch() {
  case "$(uname -m 2>/dev/null)" in
  aarch64 | arm64)
    _RIVER_PILOT_ARCH="aarch64"
    _RIVER_PILOT_LOADER="ld-linux-aarch64.so.1"
    _RIVER_PILOT_TARGET_TRIPLE="aarch64-linux-gnu"
    ;;
  x86_64 | amd64 | x64)
    _RIVER_PILOT_ARCH="x86_64"
    _RIVER_PILOT_LOADER="ld-linux-x86-64.so.2"
    _RIVER_PILOT_TARGET_TRIPLE="x86_64-linux-gnu"
    ;;
  *)
    log_error "Unsupported architecture: $(uname -m 2>/dev/null)"
    return 1
    ;;
  esac
  return 0
}

_river_pilot_is_installed() {
  [[ -f "$PREFIX/bin/river-pilot" ]] || return 1
  grep -q "river-pilot wrapper (core-termux)" "$PREFIX/bin/river-pilot" 2>/dev/null || return 1
  [[ -f "$RIVER_PILOT_BIN" ]]
}

_river_pilot_installed_build() {
  if [[ -f "$RIVER_PILOT_DATA_DIR/build-id" ]]; then
    tr -d '[:space:]' <"$RIVER_PILOT_DATA_DIR/build-id" 2>/dev/null
  fi
}

_river_pilot_latest_tag() {
  local raw
  raw=$(curl -fsSL "https://api.github.com/repos/riverai-org/river-pilot/releases/latest" 2>/dev/null)
  echo "$raw" | grep -m1 '"tag_name":' | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/'
}

_river_pilot_remote_build() {
  local raw tag
  raw=$(_spin_capture "Checking GitHub" curl -fsSL "https://api.github.com/repos/riverai-org/river-pilot/releases/latest" 2>/dev/null)
  tag=$(echo "$raw" | grep -m1 '"tag_name":' | sed -E 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/')
  if [[ "$tag" == river-pilot/* ]]; then
    echo "${tag#river-pilot/}"
  fi
}

_river_pilot_dependencies() {
  loading "Installing glibc and dependencies" _river_pilot_dependencies_impl
}

_river_pilot_dependencies_impl() {
  if [[ ! -f $PREFIX/etc/apt/sources.list.d/glibc.list ]]; then
    if ! yes | pkg install glibc-repo &>>"$LOG_FILE"; then
      log_error "Failed to install glibc-repo"
      return 1
    fi
  fi

  if [[ ! -f $PREFIX/glibc/lib/libc.so.6 ]]; then
    if ! yes | pkg install glibc &>>"$LOG_FILE"; then
      log_error "Failed to install glibc"
      return 1
    fi
  fi

  declare -A DEPS=(
    ["curl"]="curl"
    ["tar"]="tar"
    ["patchelf"]="patchelf"
    ["clang"]="clang"
    ["git"]="git"
    ["ripgrep"]="rg"
  )

  # ca-certificates has no binary; check its cert file instead.
  if [ ! -f "$PREFIX/etc/tls/cert.pem" ]; then
    if ! yes | pkg install ca-certificates &>>"$LOG_FILE"; then
      log_error "Failed to install ca-certificates"
      return 1
    fi
  fi

  local pkg_name bin_name
  for pkg_name in "${!DEPS[@]}"; do
    bin_name="${DEPS[$pkg_name]}"
    if ! command -v "$bin_name" &>/dev/null; then
      if ! yes | pkg install "$pkg_name" &>>"$LOG_FILE"; then
        log_error "Failed to install $pkg_name"
        return 1
      fi
    fi
  done

  return 0
}

_river_pilot_compile_shim() {
  loading "Compiling Termux network shim" _river_pilot_compile_shim_impl
}

_river_pilot_compile_shim_impl() {
  local src="$CORE_PATH/tools/ai/river-pilot/helper/river_pilot_shim.c"
  if [ ! -f "$src" ]; then
    log_error "Termux network shim source not found at $src"
    return 1
  fi
  if [ ! -d "$PREFIX/glibc/include" ]; then
    log_error "glibc headers not found (run: pkg install glibc)"
    return 1
  fi

  local resource_include
  resource_include="$(clang -print-resource-dir)/include"

  mkdir -p "$(dirname "$RIVER_PILOT_SHIM_PATH")"
  if ! clang --target="$_RIVER_PILOT_TARGET_TRIPLE" -fPIC -shared -O2 -nostdlib \
    -isystem "$resource_include" -isystem "$PREFIX/glibc/include" \
    -Wl,--allow-shlib-undefined \
    -o "$RIVER_PILOT_SHIM_PATH" "$src" &>>"$LOG_FILE"; then
    log_error "Failed to compile Termux network shim"
    return 1
  fi

  return 0
}

_river_pilot_download_binary() {
  loading "Downloading River Pilot" _river_pilot_download_binary_impl
}

_river_pilot_download_binary_impl() {
  _river_pilot_set_arch || return 1

  local tag
  tag=$(_river_pilot_latest_tag)
  if [[ -z "$tag" || "$tag" != river-pilot/* ]]; then
    log_error "Failed to fetch latest River Pilot release"
    return 1
  fi

  local tarball="river-pilot-daemon-linux-$_RIVER_PILOT_ARCH.tar.gz"
  local download_url="https://github.com/riverai-org/river-pilot/releases/download/$tag/$tarball"

  rm -rf "$RIVER_PILOT_STAGE_DIR"
  mkdir -p "$RIVER_PILOT_STAGE_DIR"

  if ! curl -fsSL "$download_url" -o "$RIVER_PILOT_STAGE_DIR/pkg.tar.gz" &>>"$LOG_FILE"; then
    log_error "Failed to download River Pilot daemon"
    rm -rf "$RIVER_PILOT_STAGE_DIR"
    return 1
  fi

  if ! tar -xzf "$RIVER_PILOT_STAGE_DIR/pkg.tar.gz" -C "$RIVER_PILOT_STAGE_DIR" &>>"$LOG_FILE"; then
    log_error "Failed to extract River Pilot daemon"
    rm -rf "$RIVER_PILOT_STAGE_DIR"
    return 1
  fi

  rm -f "$RIVER_PILOT_STAGE_DIR/pkg.tar.gz"

  if [[ ! -f "$RIVER_PILOT_STAGE_DIR/river-pilot-daemon" || ! -f "$RIVER_PILOT_STAGE_DIR/build-id" ]]; then
    log_error "River Pilot daemon files not found after extraction"
    rm -rf "$RIVER_PILOT_STAGE_DIR"
    return 1
  fi

  local loader="$PREFIX/glibc/lib/$_RIVER_PILOT_LOADER"
  if [[ ! -f "$loader" ]]; then
    log_error "glibc loader not found at $loader (run: pkg install glibc)"
    rm -rf "$RIVER_PILOT_STAGE_DIR"
    return 1
  fi

  # Only change PT_INTERP; --set-rpath is avoided because it can corrupt
  # packed executables and the loader finds its libraries in Termux's glibc dir.
  if ! patchelf --set-interpreter "$loader" "$RIVER_PILOT_STAGE_DIR/river-pilot-daemon" &>>"$LOG_FILE"; then
    log_error "Failed to patch River Pilot ELF interpreter"
    rm -rf "$RIVER_PILOT_STAGE_DIR"
    return 1
  fi
  chmod +x "$RIVER_PILOT_STAGE_DIR/river-pilot-daemon"

  return 0
}

_river_pilot_swap_in() {
  rm -rf "$RIVER_PILOT_OLD_DIR"
  if [ -d "$RIVER_PILOT_DATA_DIR" ]; then
    mv "$RIVER_PILOT_DATA_DIR" "$RIVER_PILOT_OLD_DIR" || return 1
  fi
  if ! mv "$RIVER_PILOT_STAGE_DIR" "$RIVER_PILOT_DATA_DIR"; then
    log_error "Failed to move River Pilot into place"
    [ -d "$RIVER_PILOT_OLD_DIR" ] && mv "$RIVER_PILOT_OLD_DIR" "$RIVER_PILOT_DATA_DIR"
    return 1
  fi
  rm -rf "$RIVER_PILOT_OLD_DIR"
  chmod +x "$RIVER_PILOT_BIN"
  return 0
}

_river_pilot_create_wrappers() {
  cat >"$PREFIX/bin/river-pilot-daemon" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
# river-pilot-daemon wrapper (core-termux) — runs the patched glibc binary with Termux settings.
unset LD_PRELOAD LD_LIBRARY_PATH
if [ -z "\${SSL_CERT_FILE:-}" ] && [ -f "$PREFIX/etc/tls/cert.pem" ]; then
  export SSL_CERT_FILE="$PREFIX/etc/tls/cert.pem"
fi
if [ -z "\${SSL_CERT_DIR:-}" ] && [ -d "$PREFIX/etc/tls" ]; then
  export SSL_CERT_DIR="$PREFIX/etc/tls"
fi
# Android denies NETLINK_ROUTE to apps; preload a getifaddrs() fallback so
# Iroh sees this machine's address and can connect its relays for phone pairing.
if [ -f "$RIVER_PILOT_SHIM_PATH" ]; then
  export LD_PRELOAD="$RIVER_PILOT_SHIM_PATH"
fi
RP_STORE="\$HOME/.local/share/river-pilot"
RP_STATE="\$HOME/.local/state/river-pilot"
# Android denies hard links (EACCES), which River Pilot treats as a fatal
# publish error for its private Iroh key files. Seed them before the daemon
# needs them; the key is 32 random bytes and the host record is the existing
# remote-control-host-id.
if [ -f "\$RP_STORE/remote-control-host-id" ]; then
  if [ ! -e "\$RP_STORE/iroh.key" ]; then
    (umask 077; head -c 32 /dev/urandom > "\$RP_STORE/iroh.key") 2>/dev/null || true
    chmod 600 "\$RP_STORE/iroh.key" 2>/dev/null || true
  fi
  if [ ! -e "\$RP_STORE/iroh.key.host" ]; then
    RP_HOST="\$(tr -d '[:space:]' < "\$RP_STORE/remote-control-host-id" 2>/dev/null)"
    if [ -n "\$RP_HOST" ]; then
      (umask 077; echo "\$RP_HOST" > "\$RP_STORE/iroh.key.host") 2>/dev/null || true
      chmod 600 "\$RP_STORE/iroh.key.host" 2>/dev/null || true
    fi
  fi
fi
# Clear a stale pidfile left by a daemon killed by Android; start otherwise
# tries to inspect the dead loop's process ancestry and fails on Termux.
if [ "\$1" = "start" ] && [ -f "\$RP_STATE/daemon.pid" ]; then
  RP_PID="\$(cat "\$RP_STATE/daemon.pid" 2>/dev/null)"
  if [ -n "\$RP_PID" ] && ! kill -0 "\$RP_PID" 2>/dev/null; then
    rm -f "\$RP_STATE/daemon.pid"
  fi
fi
exec "$RIVER_PILOT_BIN" "\$@"
EOF
  chmod +x "$PREFIX/bin/river-pilot-daemon"

  cat >"$PREFIX/bin/river-pilot" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
# river-pilot wrapper (core-termux) — River Pilot CLI.
exec "$PREFIX/bin/river-pilot-daemon" cli "\$@"
EOF
  chmod +x "$PREFIX/bin/river-pilot"

  return 0
}

install_river_pilot() {
  if _river_pilot_is_installed; then
    mkdir -p "$(dirname "$LOG_FILE")"
    _river_pilot_dependencies || return 1
    _river_pilot_set_arch || return 1
    _river_pilot_compile_shim || return 1
    _river_pilot_create_wrappers || return 1
    log_info "River Pilot is already installed"
    return 2
  fi

  log_info "Installing River Pilot..."

  mkdir -p "$(dirname "$LOG_FILE")"

  _river_pilot_dependencies || return 1
  _river_pilot_set_arch || return 1
  _river_pilot_download_binary || return 1
  _river_pilot_compile_shim || return 1
  _river_pilot_swap_in || return 1
  _river_pilot_create_wrappers || return 1

  log_success "River Pilot installed successfully"
  return 0
}

uninstall_river_pilot() {
  _walkie_remove_wrapper river-pilot river-pilot-daemon
  if ! _river_pilot_is_installed && ! command -v river-pilot &>/dev/null && [[ ! -d "$RIVER_PILOT_DATA_DIR" ]]; then
    log_info "River Pilot is not installed"
    return 2
  fi

  if command -v river-pilot-daemon &>/dev/null; then
    river-pilot-daemon stop &>/dev/null || true
  fi

  confirm_remove_configs "River Pilot" \
    "$HOME/.config/river-pilot" \
    "$HOME/.local/share/river-pilot" \
    "$HOME/.local/state/river-pilot"

  log_info "Uninstalling River Pilot..."
  mkdir -p "$(dirname "$LOG_FILE")"

  loading "Removing River Pilot" _uninstall_river_pilot_impl

  log_success "River Pilot uninstalled"
  return 0
}

_uninstall_river_pilot_impl() {
  rm -f "$PREFIX/bin/river-pilot" "$PREFIX/bin/river-pilot-daemon"
  rm -rf "$RIVER_PILOT_DATA_DIR" "$RIVER_PILOT_STAGE_DIR" "$RIVER_PILOT_OLD_DIR"
  return 0
}

update_river_pilot() {
  if ! _river_pilot_is_installed; then
    log_warn "River Pilot: not installed"
    return 0
  fi

  local installed_build remote_build
  installed_build=$(_river_pilot_installed_build)
  remote_build=$(_river_pilot_remote_build)

  if [[ -z "$remote_build" ]]; then
    log_warn "River Pilot: could not detect remote build"
    return 0
  fi

  if [[ -n "$installed_build" && "$installed_build" == "$remote_build" ]]; then
    log_success "River Pilot is already up to date ($installed_build)"
    return 2
  fi

  local installed_display="${installed_build:-unknown}"
  log_info "River Pilot: ${D_GREEN}${installed_display}${D_NC} → ${D_CYAN}${remote_build}${D_NC}"

  local confirm_var
  read_confirm_default "Update River Pilot to $remote_build?" "y" confirm_var
  if [[ "$confirm_var" != "y" ]]; then
    log_info "Skipped River Pilot"
    return 0
  fi

  _update_river_pilot
}

_update_river_pilot() {
  loading "Updating River Pilot" _update_river_pilot_impl
}

_update_river_pilot_impl() {
  _river_pilot_dependencies_impl || return 1
  _river_pilot_set_arch || return 1
  _river_pilot_download_binary_impl || return 1
  _river_pilot_compile_shim_impl || return 1
  _river_pilot_swap_in || return 1
  _river_pilot_create_wrappers || return 1
  log_success "River Pilot updated"
  return 0
}

reinstall_river_pilot() {
  uninstall_river_pilot
  install_river_pilot
}
