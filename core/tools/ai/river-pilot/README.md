# River Pilot

River Pilot — a daemon and terminal CLI that runs teams of coding agents in persistent threads, with warps, hosts, git worktrees and pull requests.

**Release:** river-pilot-daemon-linux-aarch64.tar.gz (GNU/Linux aarch64)
**Repository:** https://github.com/riverai-org/river-pilot
**Official docs:** https://github.com/riverai-org/river-pilot/blob/main/docs/daemon-and-cli.md
**License:** Apache-2.0

## Description

River Pilot runs every thread inside `river-pilot-daemon`, so work continues while the window is closed. The daemon also ships the `river-pilot` CLI (`river-pilot-daemon cli`). Core-Termux installs the official Linux daemon from GitHub Releases, patches its glibc ELF interpreter for Termux, and creates wrappers in `$PREFIX/bin`.

## Why the Termux Wrapper?

- **glibc binary on bionic Termux:** the upstream daemon is a glibc aarch64 executable whose interpreter is `/lib/ld-linux-aarch64.so.1`. Core-Termux patches `PT_INTERP` to Termux's glibc loader (`$PREFIX/glibc/lib/ld-linux-aarch64.so.1`) and runs it with `LD_PRELOAD`/`LD_LIBRARY_PATH` cleared, since bionic's `libtermux-exec-ld-preload.so` is not a valid glibc preload.
- **No systemd on Termux:** the daemon is not installed as a systemd service. Start it explicitly with `river-pilot-daemon start`; it runs in a background restart loop. Use `river-pilot-daemon status` and `river-pilot-daemon stop` to manage it.
- **CLI wrapper:** `river-pilot` calls `river-pilot-daemon cli`, matching the Linux installer's launcher so thread, chat, chief, board and other CLI commands work from a shell.
- **Android network restrictions:** the glibc build cannot use `NETLINK_ROUTE` to enumerate interfaces and cannot open `/etc/resolv.conf`. The wrapper preloads the small `helper/river_pilot_shim.c` shim, which supplies `getifaddrs()` from a UDP route lookup and redirects resolver reads to `$PREFIX/etc/resolv.conf`, so Iroh can connect its relays for phone pairing.
- **Android hard links and stale pidfiles:** the wrapper seeds the missing `iroh.key` / `iroh.key.host` files before River Pilot needs them and clears a dead `daemon.pid` so `phones enable` and `start` work on Termux.

## Dependencies

- glibc, curl, tar, patchelf, ca-certificates, git, ripgrep

## Install

```bash
core install ai --river-pilot
```

## Start and configure

```bash
river-pilot-daemon start
river-pilot-daemon status
river-pilot-daemon onboard doctor
```

`onboard doctor` prints the exact next command for adding a provider or signing in. The daemon reads `~/.config/river-pilot/config.toml`; threads and state live in `~/.local/share/river-pilot` and `~/.local/state/river-pilot`.

## Uninstall

```bash
core uninstall ai --river-pilot
```

Stops a running daemon, removes the package and wrappers, and asks before deleting River Pilot config, data and state.

## Update

```bash
core update ai --river-pilot
```

Checks the latest GitHub release build ID and replaces the daemon in place; existing data and sign-in are kept.

## Commands

| Command | Description |
|---------|-------------|
| `river-pilot` | River Pilot CLI (`river-pilot-daemon cli`) |
| `river-pilot-daemon` | Daemon and host commands: `run`, `start`, `stop`, `status`, `send`, `onboard`, `sign-in`, `pair`, `phones`, `hosts` |
| `river-pilot chat` | Full-screen terminal UI for threads (`--plain` for line mode) |

## Notes

- The daemon is installed at `~/.local/share/core-termux-data/river-pilot/river-pilot-daemon` with its build metadata beside it.
- Wrappers live in `$PREFIX/bin`; the `river-pilot` wrapper is the CLI entry point.
- River Pilot's own auto-update installer is not used; `core update ai --river-pilot` manages the binary on Termux.
