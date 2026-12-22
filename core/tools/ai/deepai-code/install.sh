#!/data/data/com.termux/files/usr/bin/bash

import "@/utils/log"
import "@/utils/colors"
import "@/utils/version"
import "@/utils/uninstall"
import "@/utils/walkie"

# DeepAI Code on Termux:
# The npm launcher (deno/npm optional-dependency scheme) picks its binary from
# process.platform + process.arch, so on Android it reports "no build for this
# platform (android-arm64)" and skips the linux optional package under bun/npm.
# Instead, fetch the official linux tarball directly from the npm registry,
# cache it in ~/.local/share/core-termux-data/deepai-code, patch the ELF
# interpreter of both glibc executables to the Termux glibc loader
# (patchelf --set-interpreter only, never --set-rpath), and run it through a
# small wrapper in $PREFIX/bin.

LOG_FILE="$CORE_CACHE/install_ai.log"
DEEPAI_DATA_DIR="$HOME/.local/share/core-termux-data/deepai-code"
DEEPAI_STAGE_DIR="$DEEPAI_DATA_DIR.new"
DEEPAI_OLD_DIR="$DEEPAI_DATA_DIR.old"
DEEPAI_SHIM_PATH="$PREFIX/lib/deepai-code-link-shim.so"

_DEEPAI_NPM_ARCH=""
_DEEPAI_LOADER=""
_DEEPAI_TARGET_TRIPLE=""

_deepai_set_arch() {
  case "$(uname -m 2>/dev/null)" in
  aarch64 | arm64)
    _DEEPAI_NPM_ARCH="arm64"
    _DEEPAI_LOADER="ld-linux-aarch64.so.1"
    _DEEPAI_TARGET_TRIPLE="aarch64-linux-gnu"
    ;;
  x86_64 | amd64 | x64)
    _DEEPAI_NPM_ARCH="x64"
    _DEEPAI_LOADER="ld-linux-x86-64.so.2"
    _DEEPAI_TARGET_TRIPLE="x86_64-linux-gnu"
    ;;
  *)
    log_error "Unsupported architecture: $(uname -m 2>/dev/null)"
    return 1
    ;;
  esac
  return 0
}

_get_latest_deepai_version_silent() {
  curl -fsSL "https://registry.npmjs.org/deepai-code/latest" 2>/dev/null |
    grep -oE '"version":"[^"]*"' | head -1 | cut -d'"' -f4
}

_get_latest_deepai_version() {
  local raw
  raw=$(_spin_capture "Checking npm" curl -fsSL "https://registry.npmjs.org/deepai-code/latest" 2>/dev/null)
  echo "$raw" | grep -oE '"version":"[^"]*"' | head -1 | cut -d'"' -f4
}

_deepai_install_deps() {
  loading "Installing glibc and dependencies" _deepai_install_deps_impl
}

_deepai_install_deps_impl() {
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
    ["ca-certificates"]="cert.pem"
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
    [ "$pkg_name" = "ca-certificates" ] && continue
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

_deepai_download_binary() {
  loading "Downloading DeepAI Code" _deepai_download_binary_impl "$@"
}

_deepai_download_binary_impl() {
  local version="$1"
  if [ -z "$version" ]; then
    log_error "Failed to fetch latest DeepAI Code version"
    return 1
  fi

  local tarball="cli-linux-$_DEEPAI_NPM_ARCH-$version.tgz"
  local download_url="https://registry.npmjs.org/@deepai-code/cli-linux-$_DEEPAI_NPM_ARCH/-/$tarball"

  rm -rf "$DEEPAI_STAGE_DIR"
  mkdir -p "$DEEPAI_STAGE_DIR"

  if ! curl -fsSL "$download_url" -o "$DEEPAI_STAGE_DIR/pkg.tgz" &>>"$LOG_FILE"; then
    log_error "Failed to download DeepAI Code binary"
    rm -rf "$DEEPAI_STAGE_DIR"
    return 1
  fi

  if ! tar -zxf "$DEEPAI_STAGE_DIR/pkg.tgz" -C "$DEEPAI_STAGE_DIR" --strip-components=1 &>>"$LOG_FILE"; then
    log_error "Failed to extract DeepAI Code binary"
    rm -rf "$DEEPAI_STAGE_DIR"
    return 1
  fi

  rm -f "$DEEPAI_STAGE_DIR/pkg.tgz"

  if [ ! -f "$DEEPAI_STAGE_DIR/deepai-code" ]; then
    log_error "DeepAI Code binary not found after extraction"
    rm -rf "$DEEPAI_STAGE_DIR"
    return 1
  fi

  return 0
}

_deepai_patch_binaries() {
  loading "Patching DeepAI Code for Termux" _deepai_patch_binaries_impl
}

_deepai_patch_binaries_impl() {
  local loader="$PREFIX/glibc/lib/$_DEEPAI_LOADER"
  if [ ! -f "$loader" ]; then
    log_error "glibc loader not found at $loader (run: pkg install glibc)"
    return 1
  fi

  # Both binaries are glibc ELF executables. Only change PT_INTERP:
  # --set-rpath is avoided because it corrupts Bun-packed executables.
  local bin
  for bin in "$DEEPAI_STAGE_DIR/deepai-code" \
    "$DEEPAI_STAGE_DIR/resource-monitor/t3-resource-monitor"; do
    [ -f "$bin" ] || continue
    if ! patchelf --set-interpreter "$loader" "$bin" &>>"$LOG_FILE"; then
      log_error "Failed to patch $(basename "$bin") ELF interpreter"
      return 1
    fi
    chmod +x "$bin"
  done

  return 0
}

_deepai_compile_shim() {
  loading "Compiling hard-link shim" _deepai_compile_shim_impl
}

_deepai_compile_shim_impl() {
  local src="$CORE_PATH/tools/ai/deepai-code/helper/deepai_link_shim.c"
  if [ ! -f "$src" ]; then
    log_error "Shim source not found at $src"
    return 1
  fi
  if [ ! -d "$PREFIX/glibc/include" ]; then
    log_error "glibc headers not found (run: pkg install glibc)"
    return 1
  fi

  local resource_include
  resource_include="$(clang -print-resource-dir)/include"

  mkdir -p "$(dirname "$DEEPAI_SHIM_PATH")"
  if ! clang --target="$_DEEPAI_TARGET_TRIPLE" -fPIC -shared -O2 -nostdlib \
    -isystem "$resource_include" -isystem "$PREFIX/glibc/include" \
    -Wl,--allow-shlib-undefined \
    -o "$DEEPAI_SHIM_PATH" "$src" &>>"$LOG_FILE"; then
    log_error "Failed to compile hard-link shim"
    return 1
  fi

  return 0
}

_deepai_swap_in() {
  rm -rf "$DEEPAI_OLD_DIR"
  if [ -d "$DEEPAI_DATA_DIR" ]; then
    mv "$DEEPAI_DATA_DIR" "$DEEPAI_OLD_DIR" || return 1
  fi
  if ! mv "$DEEPAI_STAGE_DIR" "$DEEPAI_DATA_DIR"; then
    log_error "Failed to move DeepAI Code into place"
    [ -d "$DEEPAI_OLD_DIR" ] && mv "$DEEPAI_OLD_DIR" "$DEEPAI_DATA_DIR"
    return 1
  fi
  rm -rf "$DEEPAI_OLD_DIR"
  chmod +x "$DEEPAI_DATA_DIR/deepai-code"
  return 0
}

_deepai_create_wrapper() {
  cat >"$PREFIX/bin/deepai-code" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
# deepai-code wrapper — runs the patched glibc binary with Termux settings.
unset LD_PRELOAD LD_LIBRARY_PATH
if [ -z "\${SSL_CERT_FILE:-}" ] && [ -f "$PREFIX/etc/tls/cert.pem" ]; then
  export SSL_CERT_FILE="$PREFIX/etc/tls/cert.pem"
fi
if [ -z "\${SSL_CERT_DIR:-}" ] && [ -d "$PREFIX/etc/tls" ]; then
  export SSL_CERT_DIR="$PREFIX/etc/tls"
fi
# Android denies hard links; the shim falls back to an exclusive-create copy.
if [ -f "$DEEPAI_SHIM_PATH" ]; then
  export LD_PRELOAD="$DEEPAI_SHIM_PATH"
fi
exec "$DEEPAI_DATA_DIR/deepai-code" "\$@"
EOF
  chmod +x "$PREFIX/bin/deepai-code"
  return 0
}

_deepai_install_binaries() {
  local version="$1"
  _deepai_set_arch || return 1
  _deepai_download_binary "$version" || return 1
  _deepai_patch_binaries || return 1
  _deepai_compile_shim || return 1
  _deepai_swap_in || return 1
  _deepai_create_wrapper || return 1
  printf '%s' "$version" >"$DEEPAI_DATA_DIR/.version"
  return 0
}

install_deepai_code() {
  if command -v deepai-code &>/dev/null; then
    log_info "DeepAI Code is already installed"
    return 2
  fi

  log_info "Installing DeepAI Code..."
  mkdir -p "$(dirname "$LOG_FILE")"

  _deepai_install_deps || return 1

  local version
  version=$(_get_latest_deepai_version_silent)
  _deepai_install_binaries "$version" || return 1

  log_success "DeepAI Code installed successfully"
  return 0
}

uninstall_deepai_code() {
  _walkie_remove_wrapper deepai-code
  mkdir -p "$(dirname "$LOG_FILE")"

  if [ ! -f "$PREFIX/bin/deepai-code" ] && [ ! -d "$DEEPAI_DATA_DIR" ]; then
    log_warn "DeepAI Code is not installed"
    return 1
  fi

  confirm_remove_configs "DeepAI Code" \
    "$HOME/.deepai-code"

  loading "Uninstalling DeepAI Code" _uninstall_deepai_code_impl
}

_uninstall_deepai_code_impl() {
  rm -f "$PREFIX/bin/deepai-code" "$DEEPAI_SHIM_PATH"
  rm -rf "$DEEPAI_DATA_DIR" "$DEEPAI_STAGE_DIR" "$DEEPAI_OLD_DIR"
  return 0
}

_update_deepai_code() {
  mkdir -p "$(dirname "$LOG_FILE")"

  _deepai_install_deps || return 1

  local version
  version=$(_get_latest_deepai_version_silent)
  _deepai_install_binaries "$version" || return 1

  log_success "DeepAI Code updated"
  return 0
}

update_deepai_code() {
  _check_update_needed "DeepAI Code" "$(_get_installed_version deepai-code)" "$(_get_latest_deepai_version)" _update_deepai_code
}

reinstall_deepai_code() {
  uninstall_deepai_code
  install_deepai_code
}
