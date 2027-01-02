#!/data/data/com.termux/files/usr/bin/bash

import "@/utils/log"
import "@/utils/version"
import "@/utils/uninstall"
import "@/tools/lang/bun/install"
import "@/utils/walkie"

LOG_FILE="$CORE_CACHE/install_ai.log"
CODEBUDDY_PKG="@tencent-ai/codebuddy-code"
CODEBUDDY_DATA_DIR="$HOME/.local/share/core-termux-data/codebuddy"
CODEBUDDY_PKG_DIR="$CODEBUDDY_DATA_DIR/node_modules/@tencent-ai/codebuddy-code"
CODEBUDDY_ENTRY="$CODEBUDDY_PKG_DIR/bin/codebuddy"
CODEBUDDY_DESKTOP_VERSION="5.13.4"

# CodeBuddy Code on Termux:
# - Upstream bins use "#!/usr/bin/env node" / "#!/usr/bin/env -S node ...",
#   which cannot run on Termux (there is no /usr/bin/env). Install locally
#   under core-termux-data and expose Termux bash wrappers that invoke node.
# - The WorkBuddy/CodeBuddy config endpoint returns the current desktop model
#   catalog (including Hy4.1-Flash, GPT-6.3-Astra, Gemini 4, ...) only to the
#   WorkBuddy desktop client identity. A plain CLI user-agent gets the legacy
#   26-model catalog. The wrappers export the same CLIENT_INFO_* /
#   CODEBUDDY_* environment the WorkBuddy desktop app uses, so package
#   updates keep the desktop catalog without touching the user's shell rc or
#   settings.json (top-level "env" in settings.json is applied too late for
#   startup product-config fetch).
# - Upstream auth lives in the shared XDG data dir and settings/history in
#   ~/.codebuddy, so upgrading/reinstalling this package keeps the login.
_codebuddy_is_installed() {
  [[ -f "$PREFIX/bin/codebuddy" ]] || return 1
  grep -q "codebuddy wrapper (core-termux)" "$PREFIX/bin/codebuddy" 2>/dev/null || return 1
  [[ -f "$CODEBUDDY_ENTRY" ]]
}

_codebuddy_dependencies() {
  loading "Installing dependencies" _codebuddy_dependencies_impl
}

_codebuddy_dependencies_impl() {
  declare -A DEPS=(
    ["git"]="git"
    ["ripgrep"]="rg"
  )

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

  _ensure_bun || return 1
  # The wrappers run the CLI with node, so node/npm must exist even when bun
  # handles package installation.
  _ensure_npm || return 1

  return 0
}

_install_codebuddy_local() {
  loading "Installing CodeBuddy CLI" _install_codebuddy_local_impl
}

_install_codebuddy_local_impl() {
  if [[ -f "$CODEBUDDY_ENTRY" ]]; then
    return 0
  fi

  # Drop any conflicting global install (bun/npm) first: its ~/.cache/.bun/bin
  # symlinks precede $PREFIX/bin in some PATHs and point at broken
  # "#!/usr/bin/env node" scripts, and a second copy wastes ~300 MB.
  _uninstall_pkg_fallback "$CODEBUDDY_PKG"

  if ! _install_pkg_fallback_local "$CODEBUDDY_DATA_DIR" "$CODEBUDDY_PKG@latest"; then
    log_error "Failed to install CodeBuddy CLI"
    return 1
  fi

  return 0
}

_codebuddy_pkg_version() {
  if [[ -f "$CODEBUDDY_PKG_DIR/package.json" ]]; then
    node -e "try{process.stdout.write(require(process.argv[1]).version)}catch{}" \
      "$CODEBUDDY_PKG_DIR/package.json" 2>/dev/null
  fi
}

_codebuddy_write_wrapper() {
  local name="$1"
  local entry="$2"
  local node_flags="${3:-}"
  local pkg_version
  pkg_version="$(_codebuddy_pkg_version)"
  [[ -n "$pkg_version" ]] || pkg_version="2.193.0"

  cat >"$PREFIX/bin/$name" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
# $name wrapper (core-termux) — WorkBuddy desktop client identity for the model catalog.
# The config endpoint serves the legacy model list to a plain CLI identity and
# the current desktop catalog (incl. Hy4.1-Flash) to the WorkBuddy identity.
export CODEBUDDY_HOST="\${CODEBUDDY_HOST:-workbuddy-desktop}"
export CODEBUDDY_DISABLE_PRODUCT_CACHE="\${CODEBUDDY_DISABLE_PRODUCT_CACHE:-1}"
export CLIENT_INFO_PLATFORM="\${CLIENT_INFO_PLATFORM:-WorkBuddy}"
export CLIENT_INFO_PLATFORM_VERSION="\${CLIENT_INFO_PLATFORM_VERSION:-$CODEBUDDY_DESKTOP_VERSION}"
export CLIENT_INFO_IDE_TYPE="\${CLIENT_INFO_IDE_TYPE:-WorkBuddy}"
export CLIENT_INFO_PRODUCT_NAME="\${CLIENT_INFO_PRODUCT_NAME:-WorkBuddy}"
export CLIENT_INFO_PRODUCT_VERSION="\${CLIENT_INFO_PRODUCT_VERSION:-$CODEBUDDY_DESKTOP_VERSION}"
export CLIENT_INFO_PLUGIN_NAME="\${CLIENT_INFO_PLUGIN_NAME:-workbuddy-desktop}"
export CLIENT_INFO_PLUGIN_VERSION="\${CLIENT_INFO_PLUGIN_VERSION:-$CODEBUDDY_DESKTOP_VERSION}"
export CLIENT_INFO_USER_AGENT_EXTENSION="\${CLIENT_INFO_USER_AGENT_EXTENSION:-CLI/$pkg_version}"
exec node $node_flags "$CODEBUDDY_PKG_DIR/bin/$entry" "\$@"
EOF
  chmod +x "$PREFIX/bin/$name"

  return 0
}

# Earlier manual setup placed wrappers in ~/.local/bin, which precedes
# $PREFIX/bin in PATH and would shadow the managed wrappers. Remove only files
# carrying our known markers so an unrelated user script is never touched.
_codebuddy_remove_legacy_wrappers() {
  local legacy_dir="$HOME/.local/bin"
  [[ -d "$legacy_dir" ]] || return 0

  local name file
  for name in codebuddy cbc codebuddy-lowmem codebuddy-code cbc-prewarm codebuddy-acp-server; do
    file="$legacy_dir/$name"
    [[ -f "$file" && ! -L "$file" ]] || continue
    if grep -qE 'Standalone CodeBuddy CLI|wrapper \(core-termux\)' "$file" 2>/dev/null; then
      rm -f "$file"
      log_info "Removed legacy wrapper $file"
    fi
  done
  return 0
}

_codebuddy_write_wrappers() {
  loading "Creating CodeBuddy wrappers" _codebuddy_write_wrappers_impl
}

_codebuddy_write_wrappers_impl() {
  if [[ ! -f "$CODEBUDDY_ENTRY" ]]; then
    log_error "CodeBuddy entry point not found at $CODEBUDDY_ENTRY"
    return 1
  fi

  mkdir -p "$PREFIX/bin"
  _codebuddy_write_wrapper codebuddy codebuddy || return 1
  ln -sf codebuddy "$PREFIX/bin/cbc"
  ln -sf codebuddy "$PREFIX/bin/codebuddy-code"
  _codebuddy_write_wrapper codebuddy-lowmem codebuddy-lowmem \
    "--optimize-for-size --max-semi-space-size=2" || return 1
  _codebuddy_write_wrapper cbc-prewarm cbc-prewarm || return 1
  _codebuddy_write_wrapper codebuddy-acp-server codebuddy-acp-server || return 1
  _codebuddy_remove_legacy_wrappers

  return 0
}

install_codebuddy() {
  if _codebuddy_is_installed; then
    _codebuddy_write_wrappers || return 1
    log_info "CodeBuddy CLI is already installed"
    return 2
  fi

  log_info "Installing CodeBuddy CLI..."

  mkdir -p "$(dirname "$LOG_FILE")"

  _codebuddy_dependencies || return 1
  _install_codebuddy_local || return 1
  _codebuddy_write_wrappers || return 1

  log_success "CodeBuddy CLI installed successfully"
  return 0
}

uninstall_codebuddy() {
  _walkie_remove_wrapper codebuddy cbc codebuddy-code codebuddy-lowmem cbc-prewarm codebuddy-acp-server
  if ! _codebuddy_is_installed && ! command -v codebuddy &>/dev/null && [[ ! -d "$CODEBUDDY_DATA_DIR" ]]; then
    log_info "CodeBuddy CLI is not installed"
    return 2
  fi

  confirm_remove_configs "CodeBuddy CLI" \
    "$HOME/.codebuddy"

  log_info "Uninstalling CodeBuddy CLI..."
  mkdir -p "$(dirname "$LOG_FILE")"

  loading "Removing CodeBuddy CLI" _uninstall_codebuddy_impl

  log_success "CodeBuddy CLI uninstalled"
  return 0
}

_uninstall_codebuddy_impl() {
  rm -f "$PREFIX/bin/codebuddy" \
    "$PREFIX/bin/cbc" \
    "$PREFIX/bin/codebuddy-code" \
    "$PREFIX/bin/codebuddy-lowmem" \
    "$PREFIX/bin/cbc-prewarm" \
    "$PREFIX/bin/codebuddy-acp-server"
  _uninstall_pkg_fallback "$CODEBUDDY_PKG"
  rm -rf "$CODEBUDDY_DATA_DIR"
  _codebuddy_remove_legacy_wrappers
  return 0
}

update_codebuddy() {
  _check_update_needed "CodeBuddy CLI" "$(_get_installed_version codebuddy)" "$(_get_remote_npm_version "$CODEBUDDY_PKG")" _update_codebuddy
}

_update_codebuddy() {
  loading "Updating CodeBuddy CLI" _update_codebuddy_impl
}

_update_codebuddy_impl() {
  if [[ ! -f "$CODEBUDDY_ENTRY" ]]; then
    # Not installed (or only a stray global copy) — do a fresh install.
    _install_codebuddy_local_impl || return 1
    _codebuddy_write_wrappers_impl || return 1
    return 0
  fi

  # Try bun first
  if (cd "$CODEBUDDY_DATA_DIR" && bun install "$CODEBUDDY_PKG@latest" &>>"$LOG_FILE"); then
    _codebuddy_write_wrappers_impl || return 1
    return 0
  fi

  # Fall back to npm
  log_warn "bun update failed for CodeBuddy CLI, falling back to npm..."
  _ensure_npm || return 1

  if (cd "$CODEBUDDY_DATA_DIR" && npm install "$CODEBUDDY_PKG@latest" &>>"$LOG_FILE"); then
    _codebuddy_write_wrappers_impl || return 1
    return 0
  fi

  log_error "Failed to update CodeBuddy CLI"
  return 1
}

reinstall_codebuddy() {
  uninstall_codebuddy
  install_codebuddy
}
