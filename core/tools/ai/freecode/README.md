# Freecode Desktop

Freecode Desktop — local and cloud coding projects with the Freecode agent.

**Official:** https://freecode.sh/docs/desktop
**Type:** AI coding agent (Electron desktop app, x64 .deb ported to arm64)

## Why Not the Official Download?

Upstream ships only x64 Linux builds. The `.deb` is an Electron app, so
Core-Termux extracts `resources/` from the official package, swaps the
native payloads to arm64, and runs `app.asar` under a stock arm64 Electron
inside proot-distro Ubuntu, displayed through Termux:X11:

- `@koromix/koffi-linux-x64` → `@koromix/koffi-linux-arm64` (same version)
- `tools/rg` (x64 ripgrep) → Ubuntu arm64 ripgrep
- `engine/opencode.exe` (x64 OpenCode) → wrapper execing the Termux
  `opencode` from `core install ai --opencode`
- `@transcribe-cpp/linux-x64-*` is dictation-only and loaded lazily; it
  stays in place and is simply unavailable on arm64
- Electron is pinned to 39: Electron 45 dies with SIGTRAP creating a
  BrowserWindow inside proot on Android (verified 2026-12-30), and
  Freecode's WebContentsView needs Electron >= 30
- `FREECODE_HOME` is set, which skips the Linux self-updater handoff;
  update with `core update ai --freecode` instead

## Dependencies

- proot-distro Ubuntu (provisioned by the installer), Termux:X11 Android
  app for the display, `opencode` for local projects

## Install

```bash
core install ai --freecode
core install ai --opencode   # engine for local projects
```

## Uninstall

```bash
core uninstall ai --freecode
```

## Update

```bash
core update ai --freecode
```

## Commands

| Command | Description |
|---------|-------------|
| `freecode` | Open Freecode Desktop in Termux:X11 |
| `freecode --xvfb` | Headless smoke run under Xvfb |
| `freecode --version` | Show installed Freecode version |

## Notes

- App data lives in `~/.local/share/core-termux-data/freecode/`; sign-in
  and projects stay in `~/.freecode`
- The wrapper is created at `$PREFIX/bin/freecode`
- GPU is disabled (`--disable-gpu --enable-unsafe-swiftshader`); the GPU
  process crashes under proot but the app runs on software rendering
