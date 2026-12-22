# DSH (DeepSeek Harness)

The DeepSeek Harness CLI — boot a DeepSeek Harness profile, manage plugins, and inspect configuration.

**Package:** `@deepseek-ai/dsh`
**Author:** DevCoreX
**Repository:** https://github.com/DevCoreXOfficial/core-termux
**Official:** https://www.npmjs.com/package/@deepseek-ai/dsh
**Type:** AI coding agent / harness CLI (npm package with native addons)
**License:** MIT

## Description

DSH is a terminal harness by DeepSeek. `dsh <profile>` boots a profile such as
`tui`, `web`, or `headless`, and `dsh plugin --profile <name> ...` manages
plugins through `pnpm`.

## Why Not `npm install -g @deepseek-ai/dsh`?

A plain npm install fails on Termux for several reasons. Core-Termux installs
the official npm package and applies these fixes:

- **Node headers:** node's bundled `config.gypi` sets `OS="android"`; node-pty's
  gyp then aborts on an undefined Android NDK variable. The installer downloads
  official nodejs.org headers via node-gyp and sets `npm_config_nodedir`.
- **spawn.h:** Termux's ndk-sysroot (API 24) hides `<spawn.h>`; koffi includes
  it unconditionally. The installer writes an unguarded shim to
  `$PREFIX/include/spawn.h`.
- **koffi:** the pinned koffi 3.1.1 calls `statx()` directly (Bionic declares it
  only at API >= 30); the installer patches the source to call
  `syscall(__NR_statx, ...)` before `npm rebuild` runs.
- **node-addon-require-builtin:** no `android-arm64` native binding exists; a
  pure-JS fallback package is installed that uses `node --expose-internals`.
- **sharp:** no `android-arm64` prebuilt; `@img/sharp-wasm32` is installed at
  the global scope with the version sharp pins.
- **Launchers:** `#!/usr/bin/env node` bins cannot run on Termux. The installer
  replaces `$PREFIX/bin/dsh` (and `$PREFIX/bin/pnpm`) with Termux bash wrappers.

## Dependencies

- nodejs-lts (>= 24.22.3 or >= 26.13.1), clang, make, cmake, pkg-config, python, git

## Install

```bash
core install ai --dsh
```

## Uninstall

```bash
core uninstall ai --dsh
```

## Update

```bash
core update ai --dsh
```

## Commands

| Command | Description |
|---------|-------------|
| `dsh tui` | Boot the TUI profile |
| `dsh web` | Boot the web profile |
| `dsh headless "run the tests"` | Answer one task, print the result, and exit |
| `dsh --help` | Show all options |

## Notes

- The package is installed globally at `$PREFIX/lib/node_modules/@deepseek-ai/dsh`
- The launcher is `$PREFIX/bin/dsh` (runs node with `--expose-internals`)
- `pnpm` is installed and wrapped for dsh's plugin manager
- Profiles and configuration live in `~/.dsh`
- Uninstall removes the dsh package, the sharp wasm runtime, and the launchers.
  The `spawn.h` shim and `pnpm` stay in place.
