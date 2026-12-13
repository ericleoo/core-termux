# OpenCode

Open-source agent that helps you write code in your terminal

**Package:** opencode (upstream v2, `@opencode/cli`)  
**Author:** DevCoreX  
**Repository:** https://github.com/DevCoreXOfficial/core-termux  
**Official:** https://github.com/anomalyco/opencode  
**Type:** AI coding agent (official musl binary + Termux patches)  
**License:** MIT (core-termux) / MIT (upstream OpenCode, musl, Alpine libs)

## Description

OpenCode is an AI-powered coding agent developed by anomalyco that runs directly in your terminal. Core-Termux installs the **current upstream v2 release**: the official `opencode-linux-<arch>-musl` binary from GitHub releases, patched at install time so it runs natively on Termux/Android — no glibc, no proot, no proot-distro, and no maintained fork.

The previous installers (glibc helper binary, glibc+proot, proot-distro Ubuntu — used for upstream v1) are obsolete: upstream is now v2, and v2's background service re-executes its own binary, which breaks under any "run the loader on the binary" scheme (`/proc/self/exe` becomes the loader). The patches below, adapted from [@nemoobc/opencode-termux](https://github.com/nemoobc/opencode-termux) (MIT), fix that properly.

## How the Termux patch works

1. **Interpreter patch (the core trick)** — `patchelf --set-interpreter` points the binary's `PT_INTERP` at a bundled musl loader in the vendor dir. The binary then execs directly, `/proc/self/exe` is the binary itself, and the background server (`serve --service`) spawns correctly. Only the interpreter is patched — never `--set-rpath`, which crashes this ~250MB Bun binary.
2. **Musl runtime libs** — Alpine `libstdc++.so.6` / `libgcc_s.so.1` (versions resolved dynamically from the Alpine CDN) are bundled in the vendor dir and fed via `LD_LIBRARY_PATH` by the wrapper.
3. **DNS** — the bundled arm64 loader (`prebuilt/`) was built with its `resolv.conf`/`hosts` paths under `$PREFIX/etc`, because `/etc` is read-only on Android. The installer/wrapper create those files when missing.
4. **`/upgrade` message** — a same-length byte patch rewrites upstream's "installation method not found" error to point at `core update ai --opencode` (upstream method detection can't know core-termux). Best-effort: if upstream changes the text, only the hint is lost.
5. **Wrapper** (`$PREFIX/bin/opencode`) — strips Bionic `LD_PRELOAD`, sets `LD_LIBRARY_PATH` + `TMPDIR=$HOME/.cache/opencode/tmp`, self-heals patches 1 and 4 if the binary is ever replaced, and stops the background service after an interactive TUI session only if it started it.

Every install/update downloads the latest upstream release, verifies it (release `SHA256SUMS`, gzip test, ELF magic/machine), builds in staging, smoke-tests, and only then swaps the vendor dir in — a failed update rolls back to the previous binary.

Stored in `~/.local/share/core-termux-data/opencode/vendor/` (binary, loader, libs, `patchelf`).

## Dependencies

- git, ripgrep, curl, tar (installed automatically if missing)
- No Node.js/Bun/glibc/proot required at runtime

## Install

```bash
core install ai --opencode
```

There is no installation-method menu anymore — one native method. An existing v1 install (old glibc/proot layout) under the same command name is migrated automatically.

A default config is installed only if you have none: `~/.config/opencode/opencode.json` (model `opencode/big-pickle`, no API key needed) and `cli.json` (Tab = switch Build/Plan agent, v1-style). Existing user config is never overwritten.

## Uninstall

```bash
core uninstall ai --opencode
```

## Update

```bash
core update ai --opencode
```

## Notes

- **x86_64:** uses the stock Alpine musl loader, so DNS relies on `/etc/resolv.conf` being readable; arm64 (real phones) is the fully supported target.
- Run `core update ai --opencode` to upgrade — OpenCode's built-in `/upgrade` will tell you the same.
- `--opencode2` installs the same v2 binary under the `opencode2` command name (deprecated alias; upstream `@opencode/cli` ships both bin names). See `../opencode2/README.md`.
