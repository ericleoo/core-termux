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
    ["nodejs-lts"]="node"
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

# The bundled DeepSeek Harness ACP agent runs under node from this tree and
# needs the same Termux fixes as the standalone dsh installer:
#   - node-addon-require-builtin has no android-arm64 binding -> pure-JS
#     fallback loaded via node --expose-internals.
#   - @deepseek-ai/node-addon-system refuses `flock` on android and its
#     prebuilt .node is glibc -> compile src/flock.c for bionic and allow
#     android in flock.js.
#   - Android denies hard links -> preload an fs.link fallback to an
#     exclusive copy in the node child (the glibc LD_PRELOAD shim does not
#     apply to bionic node).
_deepai_patch_node_runtime() {
  loading "Patching bundled DeepSeek Harness" _deepai_patch_node_runtime_impl
}

_deepai_patch_node_runtime_impl() {
  local nm="$DEEPAI_STAGE_DIR/node_modules"
  [ -d "$nm" ] || {
    log_error "node_modules missing in DeepAI Code package"
    return 1
  }

  # 1. Pure-JS node-addon-require-builtin fallback.
  local shim_dir="$nm/node-addon-require-builtin-android-arm64"
  mkdir -p "$shim_dir"
  cat >"$shim_dir/package.json" <<'SHIMEOF'
{
  "name": "node-addon-require-builtin-android-arm64",
  "version": "0.1.10",
  "description": "Termux/Android-arm64 pure-JS fallback for node-addon-require-builtin (uses --expose-internals instead of a native binding).",
  "type": "commonjs",
  "main": "index.js",
  "license": "MIT"
}
SHIMEOF
  cat >"$shim_dir/index.js" <<'SHIMEOF'
"use strict";
// Termux/Android-arm64 pure-JS fallback for node-addon-require-builtin.
// Satisfies node-addon-native-custom-loader's validation (requireBuiltin /
// isAllowedInternalId / getNativeBindingInfo) without a .node binary.
// Requires --expose-internals (injected by the Termux bin.js wrapper).
function requireBuiltin(moduleId) {
  try {
    return require(moduleId);
  } catch (error) {
    if (typeof moduleId === "string" && moduleId.startsWith("internal/") && !process.execArgv.includes("--expose-internals")) {
      const hint = new Error(
        "node-addon-require-builtin (android-arm64 JS fallback): cannot load \"" + moduleId + "\" without --expose-internals.",
        { cause: error }
      );
      hint.code = error && error.code;
      throw hint;
    }
    throw error;
  }
}
function isAllowedInternalId() {
  return true;
}
function getNativeBindingInfo() {
  return {
    mode: "js-fallback-expose-internals",
    product: "require-builtin",
    backend: "napi",
    abi: "napi-v9"
  };
}
function getBindingInfo() {
  return Object.freeze({
    mode: "js-fallback-expose-internals",
    product: "require-builtin",
    backend: "napi",
    abi: "napi-v9",
    bindingPath: __filename,
    bindingSource: "optional-package",
    optionalPackageName: "node-addon-require-builtin-android-arm64",
    platformPackageSuffix: "android-arm64"
  });
}
module.exports = {
  requireBuiltin: requireBuiltin,
  isAllowedInternalId: isAllowedInternalId,
  getNativeBindingInfo: getNativeBindingInfo,
  default: {
    requireBuiltin: requireBuiltin,
    isAllowedInternalId: isAllowedInternalId,
    getBindingInfo: getBindingInfo
  }
};
SHIMEOF

  # 2. flock binding for bionic node + android platform support.
  local nas_dir="$nm/@deepseek-ai/node-addon-system"
  local nas_pkg="$nm/@deepseek-ai/node-addon-system-linux-$_DEEPAI_NPM_ARCH"
  if [ -f "$nas_dir/src/flock.c" ] && [ -d "$nas_pkg" ]; then
    if [ ! -f "$PREFIX/include/node/node_api.h" ]; then
      log_error "node headers not found at $PREFIX/include/node (run: pkg install nodejs-lts)"
      return 1
    fi
    mkdir -p "$nas_pkg/bin/android"
    if ! clang -shared -fPIC -O2 -I "$PREFIX/include/node" \
      -o "$nas_pkg/bin/android/system.node" "$nas_dir/src/flock.c" &>>"$LOG_FILE"; then
      log_error "Failed to build flock binding for Android"
      return 1
    fi
    if ! python3 - "$nas_dir/lib/flock.js" &>>"$LOG_FILE" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    src = f.read()
if "platform !== 'android'" in src:
    sys.exit(0)
def rep(old, new):
    global src
    if src.count(old) != 1:
        sys.exit("flock.js patch failed: expected one occurrence of:\n" + old)
    src = src.replace(old, new)
rep("if (platform !== 'linux' && platform !== 'darwin') {",
    "if (platform !== 'linux' && platform !== 'darwin' && platform !== 'android') {")
rep("""        filename = join(report.header.glibcVersionRuntime ? 'glibc' : 'musl', filename);
    }
    const require = createRequire(import.meta.url);
    const manifest = require.resolve(`@deepseek-ai/node-addon-system-${platform}-${arch}/package.json`);""",
    """        filename = join(report.header.glibcVersionRuntime ? 'glibc' : 'musl', filename);
    } else if (platform === 'android') {
        filename = join('android', filename);
    }
    const require = createRequire(import.meta.url);
    const manifest = require.resolve(`@deepseek-ai/node-addon-system-${platform === 'android' ? 'linux' : platform}-${arch}/package.json`);""")
with open(path, "w", encoding="utf-8") as f:
    f.write(src)
PYEOF
    then
      log_error "Failed to patch flock.js for Android"
      return 1
    fi
  fi

  # 3. Hard-link fallback preload for the bionic node child.
  cat >"$nm/termux-link-shim.cjs" <<'LINKEOF'
"use strict";
// Termux/Android denies hard links in app storage (link(2) -> EACCES).
// Fall back to an exclusive copy so no-clobber publish protocols still work.
const fs = require("node:fs");
const fsp = fs.promises;
const COPY_EXCL = fs.constants.COPYFILE_EXCL;
function refused(err) {
  return !!err && (err.code === "EACCES" || err.code === "EPERM" || err.code === "ENOSYS" || err.code === "EOPNOTSUPP" || err.code === "ENOTSUP" || err.code === "EXDEV");
}
if (!fs.__termuxLinkShim) {
  const linkSync = fs.linkSync;
  fs.linkSync = function patchedLinkSync(existingPath, newPath) {
    try { return linkSync.call(fs, existingPath, newPath); }
    catch (err) { if (!refused(err)) throw err; return fs.copyFileSync(existingPath, newPath, COPY_EXCL); }
  };
  const link = fs.link;
  fs.link = function patchedLink(existingPath, newPath, callback) {
    if (typeof callback !== "function") return link.call(fs, existingPath, newPath, callback);
    return link.call(fs, existingPath, newPath, function (err) {
      if (!err || !refused(err)) return callback(err);
      fs.copyFile(existingPath, newPath, COPY_EXCL, callback);
    });
  };
  const linkP = fsp.link;
  fsp.link = async function patchedLinkP(existingPath, newPath) {
    try { return await linkP.call(fsp, existingPath, newPath); }
    catch (err) { if (!refused(err)) throw err; return fsp.copyFile(existingPath, newPath, COPY_EXCL); }
  };
  Object.defineProperty(fs, "__termuxLinkShim", { value: true });
}
LINKEOF

  # 4. dsh entry: deepai-code spawns `node .../dsh/lib/bin.js` without
  #    --expose-internals; re-exec once with the flag and the link shim.
  local bin_js="$nm/@deepseek-ai/dsh/lib/bin.js"
  if [ -f "$bin_js" ]; then
    if ! python3 - "$bin_js" &>>"$LOG_FILE" <<'PYEOF'
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    src = f.read()
if "core-termux Termux wrapper" in src:
    sys.exit(0)
marker = "//#region lib/types/installed-bin.js"
if marker not in src:
    sys.exit("bin.js patch failed: region marker not found")
guard = '''// core-termux Termux wrapper: DeepAI Code spawns this entry with plain node.
// Re-exec once with --expose-internals (cordis-loader + pure-JS require-builtin
// fallback) and the Android hard-link fallback preload.
import { spawnSync as __ctSpawnSync } from "node:child_process";
import { fileURLToPath as __ctFileURLToPath } from "node:url";
const __ctSelf = __ctFileURLToPath(import.meta.url);
const __ctIsMain = (typeof import.meta.main === "boolean" ? import.meta.main : process.argv[1] === __ctSelf);
if (__ctIsMain && !process.execArgv.includes("--expose-internals")) {
  const __ctShim = __ctFileURLToPath(new URL("../../../termux-link-shim.cjs", import.meta.url));
  const __ctResult = __ctSpawnSync(
    process.execPath,
    ["--expose-internals", "--require", __ctShim, __ctSelf, ...process.argv.slice(2)],
    { stdio: "inherit", env: process.env },
  );
  if (__ctResult.error) {
    console.error(__ctResult.error);
    process.exit(1);
  }
  process.exit(__ctResult.status === null ? 1 : __ctResult.status);
}
'''
src = src.replace(marker, guard + marker, 1)
with open(path, "w", encoding="utf-8") as f:
    f.write(src)
PYEOF
    then
      log_error "Failed to patch DeepSeek Harness entry point"
      return 1
    fi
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
  _deepai_patch_node_runtime || return 1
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
