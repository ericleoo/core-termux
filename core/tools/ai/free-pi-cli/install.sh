#!/data/data/com.termux/files/usr/bin/bash

import "@/utils/log"
import "@/utils/version"
import "@/utils/uninstall"
import "@/tools/lang/bun/install"
import "@/utils/walkie"

LOG_FILE="$CORE_CACHE/install_ai.log"
FREE_PI_CLI_DATA_DIR="$HOME/.local/share/core-termux-data/free-pi-cli"
FREE_PI_CLI_ENTRY="$FREE_PI_CLI_DATA_DIR/node_modules/free-pi-cli/dist/index.js"
FREE_PI_CLI_PATCH_DIR="$CORE_PATH/tools/ai/free-pi-cli/patches"

# Installed = our Termux wrapper in $PREFIX/bin pointing at a local install.
# A plain `npm i -g free-pi-cli` / `bun install -g free-pi-cli` does NOT count:
# its bin is a symlink to dist/index.js whose "#!/usr/bin/env node" shebang
# cannot run on Termux (/usr/bin/env does not exist) — see
# _write_free_pi_cli_wrapper_impl. Such a broken global install is detected
# here as "not installed" and repaired by install_free_pi_cli().
_free_pi_cli_is_installed() {
  [[ -f "$PREFIX/bin/free-pi-cli" ]] || return 1
  grep -q "free-pi-cli wrapper (core-termux)" "$PREFIX/bin/free-pi-cli" 2>/dev/null || return 1
  [[ -f "$FREE_PI_CLI_ENTRY" ]]
}

_free_pi_cli_dependencies() {
  loading "Installing dependencies" _free_pi_cli_dependencies_impl
}

_free_pi_cli_dependencies_impl() {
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
  # The wrapper runs the CLI with node (engines: node >=22.15.0), so node/npm
  # must exist even when bun handles the install.
  _ensure_npm || return 1

  return 0
}

_install_free_pi_cli_local() {
  loading "Installing Free Pi CLI" _install_free_pi_cli_local_impl
}

_install_free_pi_cli_local_impl() {
  # Drop any broken global install (npm/bun -g) first; its bin symlink and
  # package would otherwise shadow/conflict with the local install below.
  _uninstall_pkg_fallback "free-pi-cli"

  if ! _install_pkg_fallback_local "$FREE_PI_CLI_DATA_DIR" "free-pi-cli@latest"; then
    log_error "Failed to install Free Pi CLI"
    return 1
  fi

  return 0
}

# Termux/Android denies hard-link creation (EACCES) even in writable
# owner-only dirs, but upstream saves sign-in credentials atomically via
# link(tmp, credentialsPath) — first sign-in always fails there. The patch
# adds an exclusive-create+copy fallback at each link() site. Idempotent;
# must re-run after every install/update (upstream self-update wipes it,
# hence FREEPI_NO_AUTO_UPDATE=1 by default in the wrapper below).
_apply_free_pi_cli_patches() {
  loading "Patching Free Pi CLI for Termux" _apply_free_pi_cli_patches_impl
}

_apply_free_pi_cli_patches_impl() {
  local patch="$FREE_PI_CLI_PATCH_DIR/patch-hard-links.js"
  if [[ ! -f "$patch" ]]; then
    log_error "Patch source not found: $patch"
    return 1
  fi
  if [[ ! -f "$FREE_PI_CLI_ENTRY" ]]; then
    log_error "Free Pi CLI entry point not found at $FREE_PI_CLI_ENTRY"
    return 1
  fi

  if ! node "$patch" "$(dirname "$FREE_PI_CLI_ENTRY")" &>>"$LOG_FILE"; then
    log_error "Failed to apply Termux hard-link patch to Free Pi CLI"
    return 1
  fi
  return 0
}

_write_free_pi_cli_wrapper() {
  loading "Creating free-pi-cli wrapper" _write_free_pi_cli_wrapper_impl
}

# Upstream ships bin "free-pi-cli": "dist/index.js" with a
# "#!/usr/bin/env node" shebang. On Termux there is no /usr/bin/env, so the
# global bin fails with "bad interpreter" (exit 126) even though npm/bun
# report a successful install. Install locally (like command-code) and
# expose a Termux-bash wrapper that runs the entry point with node directly.
# The wrapper also defaults FREEPI_NO_AUTO_UPDATE=1: upstream in-place
# self-update would overwrite dist/ and silently wipe the hard-link patch
# above, breaking sign-in again. Updates then come from `core update`, which
# re-applies the patch; export FREEPI_NO_AUTO_UPDATE=0 to opt back in.
_write_free_pi_cli_wrapper_impl() {
  if [[ ! -f "$FREE_PI_CLI_ENTRY" ]]; then
    log_error "Free Pi CLI entry point not found at $FREE_PI_CLI_ENTRY"
    return 1
  fi

  cat >"$PREFIX/bin/free-pi-cli" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
# free-pi-cli wrapper (core-termux) — upstream "#!/usr/bin/env node" shebang does not exist on Termux; auto-update off by default (would wipe the Termux hard-link patch)
exec env FREEPI_NO_AUTO_UPDATE="\${FREEPI_NO_AUTO_UPDATE:-1}" node "$FREE_PI_CLI_ENTRY" "\$@"
EOF
  chmod +x "$PREFIX/bin/free-pi-cli"

  return 0
}

install_free_pi_cli() {
  if _free_pi_cli_is_installed; then
    # Repair path: installs created before the hard-link patch existed (or
    # wiped by an upstream self-update) are patched in place here.
    _apply_free_pi_cli_patches || return 1
    _write_free_pi_cli_wrapper || return 1
    log_info "Free Pi CLI is already installed"
    return 2
  fi

  log_info "Installing Free Pi CLI..."

  mkdir -p "$(dirname "$LOG_FILE")"

  _free_pi_cli_dependencies || return 1
  _install_free_pi_cli_local || return 1
  _apply_free_pi_cli_patches || return 1
  _write_free_pi_cli_wrapper || return 1

  log_success "Free Pi CLI installed successfully"
  return 0
}

uninstall_free_pi_cli() {
  _walkie_remove_wrapper free-pi-cli
  if ! _free_pi_cli_is_installed && ! command -v free-pi-cli &>/dev/null && [[ ! -d "$FREE_PI_CLI_DATA_DIR" ]]; then
    log_info "Free Pi CLI is not installed"
    return 2
  fi

  confirm_remove_configs "Free Pi CLI" \
    "$HOME/.free-pi"

  log_info "Uninstalling Free Pi CLI..."
  mkdir -p "$(dirname "$LOG_FILE")"

  loading "Removing Free Pi CLI" _uninstall_free_pi_cli_impl

  log_success "Free Pi CLI uninstalled"
  return 0
}

_uninstall_free_pi_cli_impl() {
  rm -f "$PREFIX/bin/free-pi-cli"
  _uninstall_pkg_fallback "free-pi-cli"
  rm -rf "$FREE_PI_CLI_DATA_DIR"
  return 0
}

update_free_pi_cli() {
  _check_update_needed "Free Pi CLI" "$(_get_installed_version free-pi-cli)" "$(_get_remote_npm_version free-pi-cli)" _update_free_pi_cli
}

_update_free_pi_cli() {
  loading "Updating Free Pi CLI" _update_free_pi_cli_impl
}

_update_free_pi_cli_impl() {
  if [[ ! -d "$FREE_PI_CLI_DATA_DIR/node_modules/free-pi-cli" ]]; then
    # Not installed (or only a broken global install) — do a fresh install
    _install_free_pi_cli_local_impl || return 1
    _apply_free_pi_cli_patches_impl || return 1
    _write_free_pi_cli_wrapper_impl || return 1
    return 0
  fi

  # Try bun first
  if (cd "$FREE_PI_CLI_DATA_DIR" && bun install "free-pi-cli@latest" &>>"$LOG_FILE"); then
    _apply_free_pi_cli_patches_impl || return 1
    _write_free_pi_cli_wrapper_impl || return 1
    return 0
  fi

  # Fall back to npm
  log_warn "bun update failed for free-pi-cli, falling back to npm..."
  _ensure_npm || return 1

  if (cd "$FREE_PI_CLI_DATA_DIR" && npm install "free-pi-cli@latest" &>>"$LOG_FILE"); then
    _apply_free_pi_cli_patches_impl || return 1
    _write_free_pi_cli_wrapper_impl || return 1
    return 0
  fi

  log_error "Failed to update Free Pi CLI"
  return 1
}

reinstall_free_pi_cli() {
  uninstall_free_pi_cli
  install_free_pi_cli
}
