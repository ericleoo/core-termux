# OpenCode2

Deprecated alias for OpenCode v2 — same binary, `opencode2` command name.

**Package:** opencode (upstream v2, `@opencode/cli`)  
**Author:** DevCoreX  
**Repository:** https://github.com/DevCoreXOfficial/core-termux  
**Official:** https://opencode.ai  
**Type:** AI coding agent (official musl binary + Termux patches)  
**License:** MIT
**Binary:** `opencode2`

## History

This module originally tracked the `@opencode-ai/cli@next` preview channel (glibc binary, `opencode2` bin) alongside the stable v1 `opencode`. Both are obsolete now:

- Upstream stable **is** v2 — and `@opencode/cli` ships `opencode` and `opencode2` as two bin names for the *same* binary.
- The `@opencode-ai/cli@next` dist-tag no longer carries a usable v2 preview, and its glibc binary's background-service bootstrap breaks on Termux anyway.

## Current behavior

`--opencode2` installs the exact same patched OpenCode v2 binary as `--opencode` (official musl build, PT_INTERP patch, bundled loader/libs — see `../opencode/README.md`), exposed as `opencode2`. The two commands share one vendor binary in `~/.local/share/core-termux-data/opencode/vendor/`:

- Uninstalling one command only removes its wrapper while the other remains.
- Updating (`core update ai --opencode2`) updates the shared binary and regenerates existing wrappers.
- A legacy npm `@opencode-ai/cli` install from the old installer is removed on uninstall.

Kept so existing `--opencode2` flags, scripts, and `core voice opencode2` keep working. New users should prefer `--opencode`.

## Install

```bash
core install ai --opencode2   # same v2 binary as --opencode, command: opencode2
```

## Uninstall

```bash
core uninstall ai --opencode2
```

## Update

```bash
core update ai --opencode2
```

Checks `opencode2 --version` against the latest upstream GitHub release.
