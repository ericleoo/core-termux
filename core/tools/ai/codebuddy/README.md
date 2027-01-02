# CodeBuddy CLI

Tencent's CodeBuddy Code CLI — an AI coding agent for the terminal, with `codebuddy`, the `cbc` alias, and a low-memory `codebuddy-lowmem` launcher.

**Package:** `@tencent-ai/codebuddy-code`
**Author:** DevCoreX
**Repository:** https://github.com/DevCoreXOfficial/core-termux
**Official:** https://www.npmjs.com/package/@tencent-ai/codebuddy-code
**Type:** AI coding agent / CLI
**License:** See upstream package

## Description

CodeBuddy Code is Tencent's terminal coding agent. Core-Termux installs the
official package locally under `~/.local/share/core-termux-data/codebuddy` and
creates Termux wrappers in `$PREFIX/bin`.

## Why Not `npm install -g @tencent-ai/codebuddy-code`?

- **Broken shebangs:** upstream bins use `#!/usr/bin/env node` and
  `#!/usr/bin/env -S node ...`; Termux has no `/usr/bin/env`, so the packaged
  binaries fail with "not found". The core-termux wrappers run `node` directly
  (and pass the V8 flags for `codebuddy-lowmem`).
- **Stale model catalog:** the config endpoint serves the legacy ~26-model
  catalog to a plain `CLI/...` client identity, and the current desktop catalog
  (including Hy4.1-Flash, GPT-6.3-Astra, Gemini 4, GLM-5.4, Qwen4-Max, ...) to
  the WorkBuddy desktop identity. The wrappers export the same `CLIENT_INFO_*`
  and `CODEBUDDY_*` variables the WorkBuddy desktop app uses, so updates keep
  the current catalog. `settings.json`'s top-level `env` object is applied too
  late for the startup product-config fetch and does not fix the catalog.

## Dependencies

- nodejs-lts (node + npm), Bun (for installation), git, ripgrep

## Install

```bash
core install ai --codebuddy
```

## Uninstall

```bash
core uninstall ai --codebuddy
```

## Update

```bash
core update ai --codebuddy
```

## Commands

| Command | Description |
|---------|-------------|
| `codebuddy` | Start the CodeBuddy CLI |
| `cbc` | Short alias for `codebuddy` |
| `codebuddy-lowmem` | Low-memory launcher (passes `--optimize-for-size --max-semi-space-size=2`) |
| `codebuddy-code` | Alias installed by the upstream package |
| `cbc-prewarm` | Upstream prewarm helper |
| `codebuddy-acp-server` | Upstream ACP server entry point |

## Notes

- The package is installed at `~/.local/share/core-termux-data/codebuddy`
- Wrappers live in `$PREFIX/bin`; the `CLIENT_INFO_USER_AGENT_EXTENSION`
  version is regenerated from the installed package on install/update
- Login/auth tokens stay in the shared XDG data dir
  (`~/.local/share/CodeBuddyExtension/Data/Public/auth/`), so sign-in survives
  updates/reinstalls
- Settings and conversation history live in `~/.codebuddy`
- Uninstall removes the package and wrappers; it asks before deleting
  `~/.codebuddy` (default: keep)
