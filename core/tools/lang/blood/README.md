# Blood

A stupidly fast systems programming language for building anything

**Package:** blood (binary toolchain)
**Author:** DevCoreX
**Repository:** https://github.com/DevCoreXOfficial/core-termux
**Official:** https://github.com/anomalyco/blood
**Type:** Language compiler (glibc binary via proot-distro)
**License:** MIT

## Description

Blood is a systems programming language that compiles to native code and WebAssembly. It features compile-time ownership checking, structured concurrency, algebraic effects/services, property-based testing, model checking, and compile-time code generation.

> [!WARNING]
> Blood is early pre-alpha and will change a lot, with no backward compatibility before 1.0. The ownership checker has known gaps and the cryptography/TLS are unaudited.

## Termux compatibility

Blood's prebuilt release is a **glibc Linux ARM64** binary (interpreter `/lib/ld-linux-aarch64.so.1`) that requires **Clang 16+** to link programs. It cannot run directly on Termux's Bionic libc.

Patching the binary for Termux (glibc-runner/patchelf) also does **not** work: Blood authenticates its precompiled standard-library store (`std-store/sysroot.k2`) against the exact compiler image, so any modification to the executable causes the compiler to refuse the bundled std-store.

The installer therefore uses the same approach as other glibc-only tools in Core-Termux:

- **proot-distro Ubuntu** provides a real glibc Linux userland. The unmodified official Blood toolchain is installed at `/root/.blood` inside Ubuntu by Blood's own installer (which verifies SHA-256 checksums).
- **Ubuntu build dependencies** — `clang` and `lld` (plus `curl`, `ca-certificates`, `tar`, `gzip`) are installed automatically inside Ubuntu so `blood build`, `blood test`, and `blood run` can link native executables.
- **Host wrapper** — `$PREFIX/bin/blood` forwards every invocation into Ubuntu with the current working directory preserved (`--work-dir "$PWD"`), so Blood works on Termux project directories and forwards stdin/stdout/stderr and exit codes.
- **Absolute-path dispatch** — the wrapper calls `/root/.blood/bin/blood` directly to avoid recursing through the bind-mounted `$PREFIX/bin`.

## Dependencies

- `proot-distro` (installed automatically via `pkg`)
- `ubuntu` container (provisioned automatically if missing, ~200 MB one-time)
- Inside Ubuntu: `clang`, `lld`, `curl`, `ca-certificates`, `tar`, `gzip` (installed automatically)

## Installation methods (interactive choice)

`core install lang --blood` asks which method to use:

1. **proot-distro (recommended)** — installs Blood's official glibc toolchain inside an Ubuntu proot container. Fast and low-memory.
2. **Bionic (experimental)** — builds the open-source Blood compiler from source for Android/Termux so it runs **without proot-distro**.

How the bionic build works:

1. The proot-distro Ubuntu Blood compiler is used only as a bootstrap seed.
2. Blood source for the matching release tag is downloaded and three Bionic compatibility fixes are applied: `faccessat` rejects glibc's nonzero `AT_EACCESS` on Android, Android/Termux app data denies `link(2)` so the `FailIfExists` file-copy publish path falls back to a checked rename, and per-UID private worker directories (`blood-locks`, `blood-cache`, dev sockets) are redirected from `/tmp` (shell-owned, not writable by app UIDs) to `$PREFIX/tmp`.
3. A lightweight NDK-compatible shim is generated around Termux's native `clang`, `ld.lld`, headers and CRT files, and Blood's `blood.drive.main` compiler is cross-built for `android-arm64` with a tiny `dlinfo` compatibility object.
4. The new native compiler seals its own `std-store` on Termux and is installed at `~/.local/share/core-termux-data/blood-native/toolchain/blood`, together with the release's share payloads — guide topics at `toolchain/share/guide` so `blood guide <topic>` and `blood guide list` work, the agent skill at `toolchain/share/skill` (also refreshed at `~/.agents/skills/blood`), and the release migrations at `toolchain/share/migrations` so `blood rewrite --to` has its `to-*.blood` files — with `$PREFIX/bin/blood` exporting `BLOOD_NATIVE_TARGET=android-arm64`, `ANDROID_NDK_HOME` to the Termux NDK shim, and `TMPDIR=$PREFIX/tmp`.

**Bionic requirements:** ~8 GB free RAM, ~3 GB temporary disk, 10-20 minutes for the first build. `BLOOD_NATIVE_JOBS` (default `2`) controls compiler parallelism. The proot seed in `/root/.blood` remains installed as the bootstrap dependency while bionic Blood is installed.

Uninstall, update and reinstall automatically detect whether Blood was installed through proot-distro or the bionic build:

```bash
core uninstall lang --blood
core update lang --blood
core reinstall lang --blood
```

## Install

```bash
core install lang --blood
```

## Uninstall

```bash
core uninstall lang --blood
```

## Update

```bash
core update lang --blood
```

## Usage

```bash
blood --help
blood -V
blood guide

blood new hello
cd hello
blood check
blood test
blood run
```

## Notes

- Commands: `blood` (also installs `blood-dev` inside Ubuntu at `/root/.blood/bin/blood-dev`)
- Blood's toolchain lives inside the Ubuntu container at `/root/.blood`
- Projects can pin a compiler version with `toolchain: "X.Y.Z"` in `package.blood` or `workspace.blood`
- `blood update` installs the latest release from inside Ubuntu; `core update lang --blood` re-runs the official installer
