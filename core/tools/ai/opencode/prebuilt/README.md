# Bundled musl loader (arm64)

`ld-musl-aarch64-termux.so` is a musl loader built from musl source with two
paths patched at build time:

```c
#define RESOLV_CONF "/data/data/com.termux/files/usr/etc/resolv.conf"
#define HOSTS_PATH  "/data/data/com.termux/files/usr/etc/hosts"
```

Stock musl reads `/etc/resolv.conf` and `/etc/hosts`. On Android `/etc` is a
symlink to the read-only `/system/etc`, which has no `resolv.conf` — so a
stock musl binary gets no working DNS without root. The patched loader reads
the Termux prefix instead, where `core-termux` creates both files
(`nameserver 1.1.1.1` / `8.8.8.8`, `127.0.0.1 localhost`) when missing.

This technique (and the loader build) is adapted from
[@nemoobc/opencode-termux](https://github.com/nemoobc/opencode-termux) (MIT).
Only the arm64 loader is shipped; x86_64 uses the stock Alpine loader, so DNS
on x86_64 Termux relies on `/etc` being readable — the arm64 phones are the
supported target.

## Rebuild

```bash
git clone https://git.musl-libc.org/git/musl && cd musl
git checkout v1.2.5   # adjust to the Alpine branch in use
sed -i 's|/etc/resolv.conf|/data/data/com.termux/files/usr/etc/resolv.conf|g; s|/etc/hosts|/data/data/com.termux/files/usr/etc/hosts|g' \
  src/internal/dynlink.c   # verify the exact defines in your musl version first
./configure --prefix=/out --target=aarch64-linux-musl --disable-shared
make -j"$(nproc)" && make install
cp /out/lib/ld-musl-aarch64.so.1 ld-musl-aarch64-termux.so
strings ld-musl-aarch64-termux.so | grep resolv.conf   # must show the $PREFIX path
```
