# Free Pi CLI (Freepi)

Free AI coding agent for your terminal — ads and a daily free allowance pay for the models. Sign in with GitHub and run `free-pi-cli`.

**Package:** free-pi-cli (npm)  
**Author:** Dennison Bertram  
**Repository:** https://github.com/dennisonbertram/free-pi-cli  
**Official:** https://freepi.ai  
**Type:** AI coding agent (local npm install + Termux wrapper)  
**License:** MIT

## Description

Freepi is a free AI coding agent for the terminal, built on Pi. First run starts a short guest trial, then asks you to sign in on freepi.ai (or use `--device-login` for a GitHub device code).

## Dependencies

- Node.js >= 22.15.0 (`engines` upstream; `nodejs-lts` installed automatically if missing)
- npm and/or Bun (Bun installed automatically if missing)
- git, ripgrep

## Install

```bash
core install ai --free-pi-cli
```

## Uninstall

```bash
core uninstall ai --free-pi-cli
```

## Update

```bash
core update ai --free-pi-cli
```

## Usage

```bash
free-pi-cli                  # Start the coding agent
free-pi-cli --continue       # Resume the last session in this folder
free-pi-cli --session <id>   # Resume a previous session
free-pi-cli --model <id>     # Start on this model (an id from /model, e.g. savant-1.4)
free-pi-cli --device-login   # Sign in with a GitHub device code instead of the browser page
free-pi-cli --help           # Show all options
```

Environment: `FREEPI_BASE_URL`, `FREEPI_DEVICE_LOGIN=1`, `FREEPI_NO_AUTO_UPDATE` (disable in-place self-update), `FREEPI_REF`, `FREEPI_SRC` — see `free-pi-cli --help`.

## Notes

- A plain `npm i -g free-pi-cli@latest` (or `bun install -g free-pi-cli`) **installs successfully on Termux but the command does not run**: upstream bin `dist/index.js` starts with `#!/usr/bin/env node`, and `/usr/bin/env` does not exist on Termux/Android, so invoking `free-pi-cli` fails with `bad interpreter: No such file or directory` (exit 126). Verified with free-pi-cli 0.6.35: `node …/dist/index.js --help` works, the global bin does not.
- Core-Termux therefore installs free-pi-cli **locally** into `~/.local/share/core-termux-data/free-pi-cli` (the `command-code` pattern) and puts a Termux-bash wrapper at `$PREFIX/bin/free-pi-cli` that runs the entry point with `node` directly:
  `exec node ~/.local/share/core-termux-data/free-pi-cli/node_modules/free-pi-cli/dist/index.js "$@"`
- If a broken global install (`npm i -g` / `bun install -g`) is present, `core install ai --free-pi-cli` removes it and replaces it with the working wrapper. Command: `free-pi-cli`
- Config and sessions live in `~/.free-pi` (removed only if you confirm at uninstall).
- **Hard-link patch:** Termux/Android denies hard-link creation (`EACCES`) even in writable owner-only directories, but upstream saves sign-in credentials atomically via `link(tmp, ~/.free-pi/agent/credentials.json)` — first sign-in therefore fails after browser connect with `EACCES: permission denied, link '….save-<uuid>' -> '…/credentials.json'`, even though regular writes/`rename()` work in that directory. Core applies `patches/patch-hard-links.js` after install/update, falling back to exclusive-create+copy (same no-clobber semantics, `0600`) at the credential save and the other `link()` sites. Verified on device: `link` fails `EACCES`, fallback creates credentials correctly and refuses to clobber.
- Upstream performs an in-place self-update by default, which would overwrite `dist/` and wipe the hard-link patch. The core wrapper therefore defaults `FREEPI_NO_AUTO_UPDATE=1` (export `FREEPI_NO_AUTO_UPDATE=0` to opt back in); update via `core update ai --free-pi-cli`, which re-applies the patch. Running `core install ai --free-pi-cli` on an existing install also re-applies it in place.
