# DeepAI Code

The DeepAI Code CLI — a self-contained coding agent executable for your platform.

**Package:** deepai-code
**Author:** DevCoreX
**Repository:** https://github.com/DevCoreXOfficial/core-termux
**Official:** https://www.npmjs.com/package/deepai-code
**Type:** AI coding agent (npm platform binary + glibc bootstrapper)
**License:** MIT

## Description

DeepAI Code is an AI coding agent that runs from the terminal. The npm package
`deepai-code` installs a small launcher that picks a platform binary from its
optional dependencies (`@deepai-code/cli-linux-arm64`, `@deepai-code/cli-linux-x64`, ...).

## Why Not `npm install -g deepai-code`?

The launcher selects the binary with `process.platform + process.arch`. On
Termux this is `android-arm64`, which is not in its supported list, so it fails
with:

```
deepai-code: no build for this platform (android-arm64)
```

Bun and npm also skip the `linux` optional dependency on Android. Core-Termux
solves this by downloading the official `@deepai-code/cli-linux-*` tarball from
the npm registry, patching the ELF interpreter of both glibc executables to the
Termux glibc loader, and running it through a wrapper.

## Dependencies

- glibc-repo, glibc, patchelf, clang, nodejs-lts, curl, tar, ca-certificates

## Install

```bash
core install ai --deepai-code
```

## Uninstall

```bash
core uninstall ai --deepai-code
```

## Update

```bash
core update ai --deepai-code
```

## Commands

| Command | Description |
|---------|-------------|
| `deepai-code chat` | Chat with the agent from this terminal |
| `deepai-code serve` | Run the server without opening a browser |
| `deepai-code --help` | Show all subcommands |

## Notes

- The binary is stored in `~/.local/share/core-termux-data/deepai-code/`
- The wrapper is created at `$PREFIX/bin/deepai-code`
- `SSL_CERT_FILE` and `SSL_CERT_DIR` default to `$PREFIX/etc/tls` in the wrapper
- Android denies hard links (`link()` returns `EACCES`), which DeepAI Code uses to save `userdata/environment-id`. The installer compiles a small glibc `LD_PRELOAD` shim (`$PREFIX/lib/deepai-code-link-shim.so`) that falls back to an exclusive-create copy at `link()`/`linkat()` call sites. Android also denies network interface listing (`getifaddrs()` returns `EACCES`), which breaks `os.networkInterfaces()`; the same shim returns a loopback-only list when that call fails. The wrapper preloads it, and the shim unsets `LD_PRELOAD` so bionic child shells are not affected
- The bundled DeepSeek Harness ACP agent runs under Termux `node` from the package's own `node_modules`, so the installer applies Termux fixes to that tree too:
  - `node-addon-require-builtin` has no `android-arm64` binding; a pure-JS fallback package (`node-addon-require-builtin-android-arm64`) loads internal modules via `--expose-internals`.
  - `@deepseek-ai/node-addon-system` refuses `flock` on Android and ships only glibc/musl builds; the installer compiles `src/flock.c` for bionic and lets `flock.js` load the Android binding.
  - Android denies hard links, which the harness uses for session persistence; a `termux-link-shim.cjs` preload falls back to an exclusive copy in the node child (the glibc `LD_PRELOAD` shim does not apply to bionic node).
  - `@deepseek-ai/dsh/lib/bin.js` is wrapped to re-exec `node` once with `--expose-internals` and the link-shim preload, since DeepAI Code spawns it with plain `node`.
- Conversations, settings, and sign-in stay in `~/.deepai-code`
