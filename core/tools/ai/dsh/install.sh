#!/data/data/com.termux/files/usr/bin/bash

import "@/utils/log"
import "@/utils/colors"
import "@/utils/version"
import "@/utils/uninstall"
import "@/utils/walkie"

LOG_FILE="$CORE_CACHE/install_ai.log"
DSH_PKG="dsh"
DSH_NPM_PKG="@deepseek-ai/dsh"
DSH_PKG_DIR="$PREFIX/lib/node_modules/@deepseek-ai/dsh"

# DSH (DeepSeek Harness) on Termux:
# The npm package is plain JS but pulls native addons (koffi, node-pty) and
# tools that assume a desktop node install. Core-Termux installs the official
# npm package globally, then applies the Termux fixes that the upstream
# install cannot do itself:
#
#   1. Node engine floor (^24.22.3 || >=26.13.1): upgrade nodejs-lts when old.
#   2. npm headers: node's bundled config.gypi sets OS="android"; node-pty's
#      gyp then takes Android branch and fails. Build against official
#      nodejs.org headers from node-gyp instead.
#   3. spawn.h shim: Termux ndk-sysroot (API 24) hides <spawn.h>; koffi
#      includes it unconditionally.
#   4. koffi@3.1.1 backport: it calls statx() directly, which Bionic declares
#      only at API >= 30. Patch the source to syscall(__NR_statx, ...) before
#      install scripts run (`npm i --ignore-scripts` first, then `npm rebuild`).
#   5. node-addon-require-builtin: no android-arm64 native binding exists, so
#      install a pure-JS fallback package that uses `node --expose-internals`.
#   6. sharp: no android-arm64 prebuilt; install @img/sharp-wasm32 matching the
#      sharp version dsh pins.
#   7. Launchers: `npm i -g` creates `#!/usr/bin/env node` bins that fail on
#      Termux (no /usr/bin/env). Replace $PREFIX/bin/dsh (and pnpm, used by
#      dsh's plugin manager) with Termux bash wrappers.

_get_dsh_remote_versions_silent() {
  # Print every published version as "version<TAB>tag1,tag2", newest first.
  # Using the full packument rather than only the `latest` dist-tag catches
  # prereleases published under `next`/`alpha` that the versions tab shows.
  local packument
  packument=$(curl -fsSL "https://registry.npmjs.org/@deepseek-ai%2fdsh" 2>/dev/null) || return 1
  [[ -z "$packument" ]] && return 1

  if command -v node &>/dev/null; then
    printf '%s' "$packument" | node -e '
      const fs = require("fs");
      const data = JSON.parse(fs.readFileSync(0, "utf8"));
      const tags = {};
      for (const [tag, ver] of Object.entries(data["dist-tags"] || {})) {
        (tags[ver] = tags[ver] || []).push(tag);
      }
      const parse = (v) => {
        const [main, pre] = v.split("-", 2);
        return { nums: main.split(".").map(Number), pre: pre ? pre.split(".") : [] };
      };
      const cmp = (a, b) => {
        const pa = parse(a), pb = parse(b);
        for (let i = 0; i < 3; i++) {
          if (pa.nums[i] !== pb.nums[i]) return pa.nums[i] - pb.nums[i];
        }
        if (!pa.pre.length && !pb.pre.length) return 0;
        if (!pa.pre.length) return 1;
        if (!pb.pre.length) return -1;
        for (let i = 0; i < Math.max(pa.pre.length, pb.pre.length); i++) {
          if (pa.pre[i] === undefined) return -1;
          if (pb.pre[i] === undefined) return 1;
          const na = /^\d+$/.test(pa.pre[i]), nb = /^\d+$/.test(pb.pre[i]);
          if (na && nb) {
            if (Number(pa.pre[i]) !== Number(pb.pre[i])) return Number(pa.pre[i]) - Number(pb.pre[i]);
          } else if (na !== nb) {
            return na ? -1 : 1;
          } else if (pa.pre[i] !== pb.pre[i]) {
            return pa.pre[i] < pb.pre[i] ? -1 : 1;
          }
        }
        return 0;
      };
      const list = Object.keys(data.versions || {}).filter((v) => !v.includes("+")).sort(cmp).reverse();
      for (const v of list) {
        console.log(v + "\t" + (tags[v] || []).join(","));
      }
    ' 2>/dev/null
  elif command -v python3 &>/dev/null; then
    printf '%s' "$packument" | python3 -c '
import json, sys
data = json.load(sys.stdin)
tags = {}
for tag, ver in data.get("dist-tags", {}).items():
    tags.setdefault(ver, []).append(tag)
def key(v):
    main, _, pre = v.partition("-")
    nums = tuple(int(x) for x in main.split("."))
    parts = []
    for p in (pre.split(".") if pre else []):
        parts.append((0, int(p)) if p.isdigit() else (1, p))
    return (nums, 1 if not pre else 0, parts)
for v in sorted((v for v in data.get("versions", {}) if "+" not in v), key=key, reverse=True):
    print(v + "\t" + ",".join(tags.get(v, [])))
' 2>/dev/null
  else
    printf '%s' "$packument" |
      grep -oE '"versions":\{[^}]*' |
      grep -oE '"[0-9]+\.[0-9]+\.[0-9]+[^"]*"' | tr -d '"' | sort -Vr | sed 's/$/\t/'
  fi
}

_get_latest_dsh_version_silent() {
  _get_dsh_remote_versions_silent | head -1 | cut -f1
}

_get_latest_dsh_version() {
  local raw
  raw=$(_spin_capture "Checking npm" _get_latest_dsh_version_silent)
  echo "$raw"
}

_get_installed_dsh_version() {
  if ! command -v dsh &>/dev/null; then
    echo ""
    return 1
  fi
  _spin_capture "Detecting DSH version" bash -c "dsh --version 2>/dev/null | head -1 | tr -d '[:space:]'"
}

_dsh_node_satisfies() {
  local major minor patch
  IFS=. read -r major minor patch <<<"$1"
  ((major == 24 && (minor > 22 || (minor == 22 && patch >= 3)) ||
    major == 26 && (minor > 13 || (minor == 13 && patch >= 1)) ||
    major > 26))
}

_dsh_install_deps() {
  loading "Installing dependencies" _dsh_install_deps_impl
}

_dsh_install_deps_impl() {
  declare -A DEPS=(
    ["nodejs-lts"]="node"
    ["clang"]="clang"
    ["make"]="make"
    ["cmake"]="cmake"
    ["pkg-config"]="pkg-config"
    ["python"]="python3"
    ["git"]="git"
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

  command -v node &>/dev/null || {
    log_error "node not available after dependency install"
    return 1
  }

  local node_ver
  node_ver="$(node -v | sed 's/^v//')"
  if ! _dsh_node_satisfies "$node_ver"; then
    # libicu is named explicitly: nodejs-lts declares it unversioned, so an
    # upgrade can leave an older libicu whose soname the new node cannot link.
    if ! yes | pkg install nodejs-lts libicu &>>"$LOG_FILE"; then
      log_error "Failed to upgrade nodejs-lts"
      return 1
    fi
    hash -r
    node_ver="$(node -v | sed 's/^v//')"
    if ! _dsh_node_satisfies "$node_ver"; then
      log_error "node v$node_ver is below DSH's engines floor (^24.22.3 || >=26.13.1). Run: pkg upgrade nodejs-lts"
      return 1
    fi
  fi

  local npm_ver
  npm_ver="$(npm -v 2>/dev/null)"
  if [[ "$(printf '%s\n11.0.0\n' "$npm_ver" | sort -V | head -n1)" != "11.0.0" ]]; then
    log_error "npm $npm_ver is too old for --allow-scripts (needs >= 11). Run: pkg upgrade"
    return 1
  fi

  # 2. Official node headers for node-gyp (avoids Termux's OS="android" gyp).
  local node_gyp dev_dir
  node_gyp="$(npm root -g)/npm/node_modules/node-gyp/bin/node-gyp.js"
  dev_dir="$HOME/.cache/node-gyp/$node_ver"
  if [[ ! -f "$dev_dir/include/node/node.h" ]]; then
    if ! node "$node_gyp" install "$node_ver" &>>"$LOG_FILE"; then
      log_error "Failed to download official node headers for v$node_ver"
      return 1
    fi
  fi
  if grep -qE '"OS"\s*:\s*"android"' "$dev_dir/include/node/config.gypi" 2>/dev/null; then
    log_warn "Cached node headers still mark OS=android; node-pty may fail to build. Remove $dev_dir and re-run."
  fi

  # 3. spawn.h shim (see comment above).
  if [[ ! -f "$PREFIX/include/spawn.h" ]]; then
    mkdir -p "$PREFIX/include"
    cat >"$PREFIX/include/spawn.h" <<'SPAWNEOF'
/* shim for Termux: Bionic provides posix_spawn since API 28 but NDK sysroot
 * with __ANDROID_API__=24 hides it behind __BIONIC_AVAILABILITY_GUARD.
 * This unguarded shim exposes it for native builds running on API 28+.
 * Source: AOSP platform_bionic libc/include/spawn.h with guards removed.
 */
#ifndef _SPAWN_H_
#define _SPAWN_H_
#include <sys/cdefs.h>
#include <sys/types.h>
#include <sched.h>
#include <signal.h>
__BEGIN_DECLS
#define POSIX_SPAWN_RESETIDS 1
#define POSIX_SPAWN_SETPGROUP 2
#define POSIX_SPAWN_SETSIGDEF 4
#define POSIX_SPAWN_SETSIGMASK 8
#define POSIX_SPAWN_SETSCHEDPARAM 16
#define POSIX_SPAWN_SETSCHEDULER 32
#if defined(__USE_GNU)
#define POSIX_SPAWN_USEVFORK 64
#define POSIX_SPAWN_SETSID 128
#endif
#define POSIX_SPAWN_CLOEXEC_DEFAULT 256
typedef struct __posix_spawnattr* posix_spawnattr_t;
typedef struct __posix_spawn_file_actions* posix_spawn_file_actions_t;
int posix_spawn(pid_t* __pid, const char* __path, const posix_spawn_file_actions_t* __actions, const posix_spawnattr_t* __attr, char* const __argv[], char* const __env[]);
int posix_spawnp(pid_t* __pid, const char* __file, const posix_spawn_file_actions_t* __actions, const posix_spawnattr_t* __attr, char* const __argv[], char* const __env[]);
int posix_spawnattr_init(posix_spawnattr_t* __attr);
int posix_spawnattr_destroy(posix_spawnattr_t* __attr);
int posix_spawnattr_setflags(posix_spawnattr_t* __attr, short __flags);
int posix_spawnattr_getflags(const posix_spawnattr_t* __attr, short* __flags);
int posix_spawnattr_setpgroup(posix_spawnattr_t* __attr, pid_t __pgroup);
int posix_spawnattr_getpgroup(const posix_spawnattr_t* __attr, pid_t* __pgroup);
int posix_spawnattr_setsigmask(posix_spawnattr_t* __attr, const sigset_t* __mask);
int posix_spawnattr_setsigmask64(posix_spawnattr_t* __attr, const sigset64_t* __mask);
int posix_spawnattr_getsigmask(const posix_spawnattr_t* __attr, sigset_t* __mask);
int posix_spawnattr_getsigmask64(const posix_spawnattr_t* __attr, sigset64_t* __mask);
int posix_spawnattr_setsigdefault(posix_spawnattr_t* __attr, const sigset_t* __mask);
int posix_spawnattr_setsigdefault64(posix_spawnattr_t* __attr, const sigset64_t* __mask);
int posix_spawnattr_getsigdefault(const posix_spawnattr_t* __attr, sigset_t* __mask);
int posix_spawnattr_getsigdefault64(const posix_spawnattr_t* __attr, sigset64_t* __mask);
int posix_spawnattr_setschedparam(posix_spawnattr_t* __attr, const struct sched_param* __param);
int posix_spawnattr_getschedparam(const posix_spawnattr_t* __attr, struct sched_param* __param);
int posix_spawnattr_setschedpolicy(posix_spawnattr_t* __attr, int __policy);
int posix_spawnattr_getschedpolicy(const posix_spawnattr_t* __attr, int* __policy);
int posix_spawn_file_actions_init(posix_spawn_file_actions_t* __actions);
int posix_spawn_file_actions_destroy(posix_spawn_file_actions_t* __actions);
int posix_spawn_file_actions_addopen(posix_spawn_file_actions_t* __actions, int __fd, const char* __path, int __flags, mode_t __mode);
int posix_spawn_file_actions_addclose(posix_spawn_file_actions_t* __actions, int __fd);
int posix_spawn_file_actions_adddup2(posix_spawn_file_actions_t* __actions, int __fd, int __new_fd);
int posix_spawn_file_actions_addchdir_np(posix_spawn_file_actions_t* __actions, const char* __path);
int posix_spawn_file_actions_addfchdir_np(posix_spawn_file_actions_t* __actions, int __fd);
__END_DECLS
#endif
SPAWNEOF
  fi

  export npm_config_nodedir="$dev_dir"
  return 0
}

_dsh_install_npm() {
  local version="$1"
  loading "Installing $DSH_NPM_PKG@$version" _dsh_install_npm_impl "$version"
}

_dsh_install_npm_impl() {
  local version="$1"

  # Two phases on purpose: lay down the tree with --ignore-scripts, patch
  # koffi's sources, then `npm rebuild` runs every install script.
  if ! npm i -g "$DSH_NPM_PKG@$version" --ignore-scripts --no-audit --no-fund &>>"$LOG_FILE"; then
    log_error "Failed to install $DSH_NPM_PKG@$version"
    return 1
  fi

  if [[ ! -d "$DSH_PKG_DIR" ]]; then
    log_error "Package dir missing after install: $DSH_PKG_DIR"
    return 1
  fi
  return 0
}

_dsh_koffi_dir() {
  local main
  main="$(node -e "process.stdout.write(require.resolve('koffi', {paths: [process.argv[1]]}))" "$DSH_PKG_DIR" 2>/dev/null || true)"
  [[ -n "$main" ]] || return 1
  echo "${main%/*}"
}

_dsh_patch_koffi() {
  loading "Patching koffi for Bionic" _dsh_patch_koffi_impl
}

_dsh_patch_koffi_impl() {
  local koffi_dir koffi_base
  koffi_dir="$(_dsh_koffi_dir)" || {
    log_error "koffi package dir not found under $DSH_PKG_DIR"
    return 1
  }
  [[ -f "$koffi_dir/cnoke.cjs" ]] || {
    log_error "koffi package dir not found under $DSH_PKG_DIR"
    return 1
  }

  koffi_base="$koffi_dir/lib/native/base/base.cc"
  [[ -f "$koffi_base" ]] || {
    log_error "koffi sources missing: $koffi_base"
    return 1
  }

  if ! python3 - "$koffi_base" &>>"$LOG_FILE" <<'PYEOF'
import sys

path = sys.argv[1]
with open(path, encoding="utf-8") as f:
    src = f.read()

if "syscall(__NR_statx" in src:
    # koffi >= 3.2 already uses the syscall form; nothing to backport.
    sys.exit(0)

def rep(old, new):
    global src
    if src.count(old) != 1:
        sys.exit("koffi patch failed: expected exactly one occurrence of:\n" + old)
    src = src.replace(old, new)

# 1. syscall() and __NR_statx need unistd.h / sys/syscall.h
rep("""    #include <sys/syscall.h>
    #include <sys/sendfile.h>""",
    """    #include <unistd.h>
    #include <sys/syscall.h>
    #include <sys/sendfile.h>""")

# 2. statx() is not declared by Bionic at API 24; call the syscall directly.
rep("""    if (statx(fd, pathname, stat_flags, stat_mask, &sxb) < 0) {
        switch (errno) {
            case ENOENT: {""",
    """    if (syscall(__NR_statx, fd, pathname, stat_flags, stat_mask, &sxb) < 0) {
        switch (errno) {
            case ENOSYS: goto fallback;

            case ENOENT: {""")

# 3. Turn the old #else fallback branch into a labelled block so old kernels
#    (< 4.11, no statx) can still use fstat()/fstatat().
rep("""    out_info->mode = (unsigned int)sxb.stx_mode & ~S_IFMT;
    out_info->uid = sxb.stx_uid;
    out_info->gid = sxb.stx_gid;
#else
""",
    """    out_info->mode = (unsigned int)sxb.stx_mode & ~S_IFMT;
    out_info->uid = sxb.stx_uid;
    out_info->gid = sxb.stx_gid;
    return StatResult::Success;
#endif
fallback:
    {
""")

rep("""    out_info->mode = (unsigned int)sb.st_mode;
    out_info->uid = (uint32_t)sb.st_uid;
    out_info->gid = (uint32_t)sb.st_gid;
#endif

    return StatResult::Success;
}
""",
    """    out_info->mode = (unsigned int)sb.st_mode;
    out_info->uid = (uint32_t)sb.st_uid;
    out_info->gid = (uint32_t)sb.st_gid;

    return StatResult::Success;
    }
}
""")

with open(path, "w", encoding="utf-8") as f:
    f.write(src)
PYEOF
  then
    log_error "koffi source patch failed"
    return 1
  fi
  return 0
}

_dsh_rebuild_native() {
  loading "Building native addons" _dsh_rebuild_native_impl
}

_dsh_rebuild_native_impl() {
  # `npm rebuild -g <dsh>` alone is not enough: it walks the actual tree from
  # the global root, and on Termux that root also holds npm/opencode/etc., so
  # rebuild only the packages under dsh that carry install scripts.
  local rebuild_pkgs
  rebuild_pkgs="$(node -e '
const fs = require("fs"), path = require("path");
const out = [], seen = new Set();
(function walk(dir, depth) {
  if (depth > 6) return;
  let ents;
  try { ents = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
  for (const e of ents) {
    if (!e.isDirectory()) continue;
    const p = path.join(dir, e.name);
    if (e.name.startsWith("@")) { walk(p, depth); continue; }
    try {
      const j = JSON.parse(fs.readFileSync(path.join(p, "package.json"), "utf8"));
      const s = j.scripts || {};
      if ((s.preinstall || s.install || s.postinstall || s.prepare) && !seen.has(j.name)) {
        seen.add(j.name);
        out.push(j.name);
      }
    } catch {}
    walk(path.join(p, "node_modules"), depth + 1);
  }
})(path.join(process.argv[1], "node_modules"), 0);
process.stdout.write(out.join(" "));
' "$DSH_PKG_DIR")"

  [[ -n "$rebuild_pkgs" ]] || {
    log_error "No packages with install scripts found under $DSH_PKG_DIR"
    return 1
  }

  if ! npm rebuild -g $rebuild_pkgs --foreground-scripts &>>"$LOG_FILE"; then
    log_error "npm rebuild failed (see $LOG_FILE)"
    return 1
  fi

  local koffi_dir
  koffi_dir="$(_dsh_koffi_dir)" || {
    log_error "koffi package not found after rebuild"
    return 1
  }
  if ! node -e "require('$koffi_dir/index.cjs')" &>>"$LOG_FILE"; then
    log_error "koffi built but its binding does not load under node v$(node -v | sed 's/^v//')"
    return 1
  fi
  return 0
}

_dsh_install_shims() {
  loading "Installing Termux compatibility shims" _dsh_install_shims_impl
}

_dsh_install_shims_impl() {
  # node-addon-require-builtin ships no android-arm64 optional package and
  # published installs carry no native sources. The launcher runs node with
  # --expose-internals, which makes plain require("internal/...") work —
  # exactly what requireBuiltin() forwards. Provide that as a pure-JS package.
  # Re-created on every run because `npm i -g` wipes PKG_DIR/node_modules.
  local shim_dir="$DSH_PKG_DIR/node_modules/node-addon-require-builtin-android-arm64"
  mkdir -p "$shim_dir"
  cat >"$shim_dir/package.json" <<'SHIMEOF'
{
  "name": "node-addon-require-builtin-android-arm64",
  "version": "0.1.6",
  "description": "Termux/Android-arm64 pure-JS fallback for node-addon-require-builtin (uses --expose-internals instead of a native binding).",
  "type": "commonjs",
  "main": "index.js",
  "license": "MIT"
}
SHIMEOF
  cat >"$shim_dir/index.js" <<'SHIMEOF'
"use strict";
// Termux/Android-arm64 pure-JS fallback for node-addon-require-builtin.
// Satisfies node-addon-native-custom-loader's tryRequirePackage validation
// (requireBuiltin / isAllowedInternalId / getNativeBindingInfo with a
// napi-v9 ABI tag) without a .node binary. Requires --expose-internals
// (provided by the $PREFIX/bin/dsh wrapper).
function requireBuiltin(moduleId) {
  try {
    return require(moduleId);
  } catch (error) {
    if (typeof moduleId === "string" && moduleId.startsWith("internal/") && !process.execArgv.includes("--expose-internals")) {
      const hint = new Error(
        "node-addon-require-builtin (android-arm64 JS fallback): cannot load \"" + moduleId + "\" without --expose-internals. Relaunch via the dsh wrapper (node --expose-internals).",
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
    // Must be the product name, not the package name: the loader compares this
    // against productForPackage("node-addon-require-builtin") === "require-builtin".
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

  # sharp has no prebuilt binary for android-arm64; install the WebAssembly
  # runtime at the global scope so the nested sharp can resolve it across dsh
  # upgrades. Match the sharp version dsh pins exactly.
  local sharp_pkg_json sharp_ver
  sharp_pkg_json="$(find "$DSH_PKG_DIR/node_modules" -maxdepth 5 -path "*/sharp/package.json" 2>/dev/null | head -1)"
  if [[ -n "$sharp_pkg_json" ]]; then
    sharp_ver="$(node -e "try{process.stdout.write(require(process.argv[1]).version)}catch{}" "$sharp_pkg_json" 2>/dev/null)"
  fi
  if [[ -z "$sharp_ver" ]]; then
    log_warn "sharp not found under dsh; skipping @img/sharp-wasm32"
    return 0
  fi

  local installed_wasm_ver
  installed_wasm_ver="$(node -e "try{process.stdout.write(require('$PREFIX/lib/node_modules/@img/sharp-wasm32/package.json').version)}catch{}" 2>/dev/null || true)"
  if [[ "$installed_wasm_ver" != "$sharp_ver" ]]; then
    if ! npm i -g "@img/sharp-wasm32@$sharp_ver" --no-audit --no-fund &>>"$LOG_FILE"; then
      log_error "Failed to install @img/sharp-wasm32@$sharp_ver"
      return 1
    fi
  fi
  return 0
}

_dsh_write_launchers() {
  loading "Creating Termux launchers" _dsh_write_launchers_impl
}

_dsh_write_launchers_impl() {
  local bin_rel real
  bin_rel="$(node -e "const p=require('$DSH_PKG_DIR/package.json');process.stdout.write(p.bin.dsh||Object.values(p.bin)[0])" 2>/dev/null)"
  real="$DSH_PKG_DIR/$bin_rel"
  [[ -f "$real" ]] || {
    log_error "DSH entry point not found: $real"
    return 1
  }

  # Replace the npm bin (which has a broken "/usr/bin/env node" shebang on
  # Termux) with a bash wrapper running node directly.
  rm -f "$PREFIX/bin/dsh"
  cat >"$PREFIX/bin/dsh" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
# dsh termux launcher (core-termux)
# --expose-internals: cordis-loader's internal-module hook (and the HMR
# service dsh always boots) needs access to node:internal; the pure-JS
# node-addon-require-builtin-android-arm64 fallback also relies on it.
REAL="$real"
[[ -x "\$REAL" ]] || { echo "dsh: \$REAL not found" >&2; exit 127; }
exec "$PREFIX/bin/node" --expose-internals "\$REAL" "\$@"
EOF
  chmod +x "$PREFIX/bin/dsh"

  # dsh's plugin manager shells out to `pnpm`; npm's global pnpm bin has the
  # same broken shebang, so install it when missing and replace its bin with a
  # node wrapper.
  local pnpm_mjs="$PREFIX/lib/node_modules/pnpm/bin/pnpm.mjs"
  if [[ ! -f "$pnpm_mjs" ]]; then
    if ! npm i -g pnpm --no-audit --no-fund &>>"$LOG_FILE"; then
      log_error "Failed to install pnpm"
      return 1
    fi
  fi
  rm -f "$PREFIX/bin/pnpm"
  cat >"$PREFIX/bin/pnpm" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
# pnpm termux launcher (core-termux)
exec "$PREFIX/bin/node" "$pnpm_mjs" "\$@"
EOF
  chmod +x "$PREFIX/bin/pnpm"
  return 0
}

_dsh_install_version() {
  local version="$1"
  _dsh_install_npm "$version" || return 1
  _dsh_patch_koffi || return 1
  _dsh_rebuild_native || return 1
  _dsh_install_shims || return 1
  _dsh_write_launchers || return 1
  return 0
}

_dsh_is_installed() {
  [[ -f "$PREFIX/bin/dsh" ]] && command -v dsh &>/dev/null && [[ -d "$DSH_PKG_DIR" ]]
}

install_dsh() {
  if command -v dsh &>/dev/null; then
    log_info "DSH is already installed"
    return 2
  fi

  log_info "Installing DSH..."
  mkdir -p "$(dirname "$LOG_FILE")"

  _dsh_install_deps || return 1

  local version
  version=$(_get_latest_dsh_version_silent)
  if [[ -z "$version" ]]; then
    log_error "Failed to fetch latest DSH version"
    return 1
  fi

  _dsh_install_version "$version" || return 1

  log_success "DSH installed successfully"
  return 0
}

uninstall_dsh() {
  _walkie_remove_wrapper dsh

  if ! _dsh_is_installed && ! command -v dsh &>/dev/null; then
    log_info "DSH is not installed"
    return 2
  fi

  confirm_remove_configs "DSH" \
    "$HOME/.dsh"

  log_info "Uninstalling DSH..."
  mkdir -p "$(dirname "$LOG_FILE")"

  loading "Removing DSH" _uninstall_dsh_impl

  log_success "DSH uninstalled"
  return 0
}

_uninstall_dsh_impl() {
  rm -f "$PREFIX/bin/dsh"
  if command -v npm &>/dev/null; then
    npm uninstall -g "$DSH_NPM_PKG" "@img/sharp-wasm32" &>>"$LOG_FILE" 2>/dev/null
  fi
  rm -rf "$DSH_PKG_DIR"
  return 0
}

_update_dsh() {
  mkdir -p "$(dirname "$LOG_FILE")"

  _dsh_install_deps || return 1

  local version
  version=$(_get_latest_dsh_version_silent)
  if [[ -z "$version" ]]; then
    log_error "Failed to fetch latest DSH version"
    return 1
  fi

  _dsh_install_version "$version" || return 1

  log_success "DSH updated"
  return 0
}

update_dsh() {
  local installed
  installed=$(_get_installed_dsh_version)

  if [[ -z "$installed" ]]; then
    _check_update_needed "DSH" "" "$(_get_latest_dsh_version)" _update_dsh
    return $?
  fi

  local rows available=()
  rows=$(_spin_capture "Checking npm" _get_dsh_remote_versions_silent)
  if [[ -z "$rows" ]]; then
    _check_update_needed "DSH" "$installed" "" _update_dsh
    return $?
  fi

  local version tags
  while IFS=$'\t' read -r version tags; do
    [[ -z "$version" ]] && continue
    if ! _compare_versions "$installed" "$version"; then
      available+=("$version"$'\t'"$tags")
    fi
  done <<<"$rows"

  if [[ ${#available[@]} -eq 0 ]]; then
    local installed_display="$installed"
    [[ "$installed_display" != v* ]] && installed_display="v$installed_display"
    log_success "DSH is already up to date ${D_NC}(${D_GREEN}${installed_display}${D_NC})"
    return 2
  fi

  local installed_display="$installed"
  [[ "$installed_display" != v* ]] && installed_display="v$installed_display"
  log_info "DSH: ${D_GREEN}${installed_display}${D_NC} — newer versions available:"
  echo

  local i=1 row
  for row in "${available[@]}"; do
    version="${row%%$'\t'*}"
    tags="${row#*$'\t'}"
    if [[ -n "$tags" ]]; then
      printf "    %2d) %-18s ${GRAY}[%s]${D_NC}\n" "$i" "$version" "${tags//,/, }"
    else
      printf "    %2d) %s\n" "$i" "$version"
    fi
    ((i++))
  done
  echo

  local choice selected
  while true; do
    read -r -p "Select a version to install [1], or 'q' to skip: " choice
    choice="${choice:-1}"
    if [[ "$choice" == "q" || "$choice" == "Q" ]]; then
      log_info "Skipped DSH"
      return 0
    fi
    if [[ "$choice" =~ ^[0-9]+$ ]] && ((choice >= 1 && choice <= ${#available[@]})); then
      selected="${available[$((choice - 1))]%%$'\t'*}"
      break
    fi
    echo "Invalid selection."
  done

  local confirm_var
  read_confirm_default "Update DSH to $selected?" "y" confirm_var
  if [[ "$confirm_var" != "y" ]]; then
    log_info "Skipped DSH"
    return 0
  fi

  mkdir -p "$(dirname "$LOG_FILE")"
  _dsh_install_deps || return 1
  _dsh_install_version "$selected" || return 1
  log_success "DSH updated to $selected"
  return 0
}

reinstall_dsh() {
  uninstall_dsh
  install_dsh
}
