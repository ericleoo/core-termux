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
