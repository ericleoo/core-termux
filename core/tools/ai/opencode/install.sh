#!/data/data/com.termux/files/usr/bin/bash

import "@/utils/log"
import "@/utils/colors"
import "@/utils/version"
import "@/utils/uninstall"
import "@/utils/walkie"

# OpenCode v2 on Termux — patch approach (technique adapted from
# @nemoobc/opencode-termux, MIT): download the OFFICIAL upstream musl binary
# at install time and patch it locally, instead of shipping/maintaining a fork:
#
#   1. PT_INTERP -> bundled Termux musl loader, via `patchelf
#      --set-interpreter` ONLY. Never --set-rpath: adding/changing a dynamic
#      segment SIGSEGVs this ~250MB Bun-compiled binary (proven). With a
#      correct interpreter the binary execs directly, /proc/self/exe is the
#      binary itself, and v2's background-service self re-exec
#      (`serve --service`) works — the failure mode of every loader-invocation
#      scheme (glibc helper, `ld-linux <bin>`, proot).
#   2. Bundled Alpine musl libstdc++/libgcc_s, fed via LD_LIBRARY_PATH in the
#      generated wrapper (RPATH is forbidden, see 1).
#   3. Custom musl loader (prebuilt/, arm64) whose resolv.conf/hosts paths
#      point at $PREFIX/etc — /etc on Android is read-only (/system/etc).
#      x86_64 uses the stock Alpine loader (DNS there relies on /etc).
#   4. Same-length byte patch of the /upgrade error text so the TUI points
#      at `core update ai --opencode` instead of "installation method not
#      found" (upstream method detection cannot know about core-termux).
#      Padding with spaces keeps every offset intact. Best-effort: anchor
#      drift upstream only loses the hint, never breaks the binary.
#   5. Wrapper sets TMPDIR=$HOME/.cache/opencode/tmp (session export writes
#      there), strips Bionic LD_PRELOAD, and self-heals 1+4 if the binary
#      is ever replaced underneath us.
#
# Every install/update re-downloads the current upstream release, verifies
# it (SHA256SUMS + gzip + ELF magic/machine), builds the vendor dir in
# staging, smoke-tests it, and only then swaps it in — a failed update
# rolls back to the previous working binary.
#
# `--opencode2` is an alias for the same v2 binary (upstream @opencode/cli
# itself ships both `opencode` and `opencode2` bins for one binary; the old
# `@opencode-ai/cli@next` preview channel this module used to track no longer
# exists as a v2 preview). See ../opencode2/install.sh.

LOG_FILE="$CORE_CACHE/install_ai.log"
OPENCODE_DATA_DIR="$HOME/.local/share/core-termux-data/opencode"
OPENCODE_VENDOR_DIR="$OPENCODE_DATA_DIR/vendor"
OPENCODE_BUILD_DIR="$OPENCODE_DATA_DIR/.build"
OPENCODE_STAGING_DIR="$OPENCODE_DATA_DIR/.vendor-new"
OPENCODE_OLD_DIR="$OPENCODE_DATA_DIR/.vendor-old"

# Set by _opencode_set_arch: arm64|x64 / aarch64|x86_64 / tarball / libc soname
_OPENCODE_ARCH=""
_OPENCODE_ALPINE_ARCH=""
_OPENCODE_TARBALL=""
_OPENCODE_LIBC=""

_opencode_set_arch() {
	case "$(uname -m 2>/dev/null)" in
	aarch64 | arm64)
		_OPENCODE_ARCH="arm64"
		_OPENCODE_ALPINE_ARCH="aarch64"
		;;
	x86_64 | amd64 | x64)
		_OPENCODE_ARCH="x64"
		_OPENCODE_ALPINE_ARCH="x86_64"
		;;
	*)
		log_error "Unsupported architecture: $(uname -m 2>/dev/null)"
		return 1
		;;
	esac
	_OPENCODE_TARBALL="opencode-linux-${_OPENCODE_ARCH}-musl.tar.gz"
	_OPENCODE_LIBC="libc.musl-${_OPENCODE_ALPINE_ARCH}.so.1"
	return 0
}

_get_latest_opencode_version() {
	curl -fsSL https://api.github.com/repos/anomalyco/opencode/releases/latest |
		grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/'
}

_opencode_install_deps() {
	loading "Installing dependencies" _opencode_install_deps_impl
}

_opencode_install_deps_impl() {
	declare -A DEPS=(
		["git"]="git"
		["ripgrep"]="rg"
		["curl"]="curl"
		["tar"]="tar"
	)

	local pkg_name bin_name
	for pkg_name in "${!DEPS[@]}"; do
		bin_name="${DEPS[$pkg_name]}"
		if ! command -v "$bin_name" &>/dev/null; then
			if ! yes | pkg install "$pkg_name" &>>"$LOG_FILE"; then
				log_error "Failed to install $pkg_name"
				return 1
			fi
		fi
	done

	return 0
}

# DNS config the bundled musl loader reads ($PREFIX/etc, writable on Termux).
_opencode_ensure_dns() {
	mkdir -p "$PREFIX/etc" 2>/dev/null || true
	if [ ! -f "$PREFIX/etc/resolv.conf" ]; then
		printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' >"$PREFIX/etc/resolv.conf" 2>/dev/null || true
	fi
	if [ ! -f "$PREFIX/etc/hosts" ]; then
		printf '127.0.0.1 localhost\n' >"$PREFIX/etc/hosts" 2>/dev/null || true
	fi
	return 0
}

# Legacy proot-distro installs (pre-v2 installer) kept the binary in an Ubuntu
# rootfs. Only used to clean those up on uninstall; never to run anything.
_opencode_detect_ubuntu_root() {
	local root
	root="$(find /data/data/com.termux -maxdepth 10 -type d \
		-name "rootfs" -path "*/containers/ubuntu/*" 2>/dev/null | head -1)"

	if [ -z "$root" ]; then
		root="$(find /data/data/com.termux -maxdepth 10 -type d \
			-name "ubuntu" -path "*/installed-rootfs/*" 2>/dev/null | head -1)"
	fi

	echo "$root"
}

# Latest Alpine branch on the CDN (v3.x). Alpine bumps package builds inside
# a branch, so filenames must be resolved dynamically — never hardcode them.
_opencode_alpine_version() {
	local v
	v="$(curl -fsSL https://dl-cdn.alpinelinux.org/alpine/ 2>/dev/null |
		grep -oE 'href="v3\.[0-9]+/"' | sed 's/href="//; s|/"||' | sort -V | tail -1)"
	if [ -n "$v" ]; then
		echo "$v"
	else
		echo "v3.21"
	fi
}

# Latest .apk filename for <name> (URL-encoded, e.g. libstdc%2B%2B) in a branch.
_opencode_alpine_pkg() {
	local name="$1" ver="$2"
	curl -fsSL "https://dl-cdn.alpinelinux.org/alpine/$ver/main/$_OPENCODE_ALPINE_ARCH/" 2>/dev/null |
		grep -oE "${name}-[0-9][^\"'<>]*\.apk" | sort -V | tail -1
}

# Minimal ELF sanity: magic + 64-bit LE + machine matches host arch.
_opencode_verify_elf() {
	local file="$1"
	local magic machine
	magic="$(od -An -tx1 -N4 "$file" 2>/dev/null | tr -d ' \n')"
	[ "$magic" = "7f454c46" ] || return 1
	machine="$(od -An -tu1 -j 18 -N 2 "$file" 2>/dev/null | tr -d ' \n')"
	case "$_OPENCODE_ARCH" in
	arm64) [ "$machine" = "1830" ] || return 1 ;;
	x64) [ "$machine" = "620" ] || return 1 ;;
	esac
	return 0
}

# Same-length byte patch of the /upgrade messages (see header, point 4).
# Best-effort: returns 0 even when an anchor drifted upstream.
_opencode_patch_messages() {
	local bin="$1"
	local pairs=(
		"Could not detect the installation method. Pass --method to choose how to upgrade OpenCode.|Update via core: core update ai --opencode"
		"Installation method not found|core update ai --opencode"
		"update skipped: installation method not found|update via: core update ai --opencode"
	)
	local exprs=()
	local pair needle rep pad spaces
	for pair in "${pairs[@]}"; do
		needle="${pair%%|*}"
		rep="${pair##*|}"
		pad=$(( ${#needle} - ${#rep} ))
		if [ "$pad" -lt 0 ]; then
			log_warn "Message patch '${rep}' longer than its anchor — skipped"
			continue
		fi
		printf -v spaces '%*s' "$pad" ''
		needle="${needle//./\\.}"
		exprs+=(-e "s|${needle}|${rep}${spaces}|g")
	done

	if LC_ALL=C grep -aqF "Could not detect the installation method. Pass --method" "$bin" 2>/dev/null; then
		if ! LC_ALL=C sed -i -b "${exprs[@]}" "$bin" &>>"$LOG_FILE"; then
			log_warn "Failed to patch /upgrade message in $bin (non-fatal)"
		else
			log_info "Patched /upgrade message to point at: core update ai --opencode"
		fi
		chmod +x "$bin" 2>/dev/null || true
	fi
	return 0
}

# patchelf --set-interpreter ONLY (never --set-rpath, see header point 1).
# The Alpine patchelf is a musl binary, so run it through the vendor loader.
# <staging-dir> <final-loader-abs-path>
_opencode_patch_interp() {
	local staging="$1" final_loader="$2"
	env -u LD_PRELOAD -u LD_PRELOAD_32BIT \
		"$staging/ld-musl.so" --library-path "$staging" \
		"$staging/patchelf" --set-interpreter "$final_loader" "$staging/opencode" \
		&>>"$LOG_FILE"
}

# arm64: shipped prebuilt loader with Termux DNS paths (prebuilt/README.md).
# x86_64: stock Alpine loader from the minirootfs of the resolved branch.
_opencode_stage_loader() {
	local staging="$1" av="$2"
	if [ "$_OPENCODE_ARCH" = "arm64" ]; then
		local src="$CORE_PATH/tools/ai/opencode/prebuilt/ld-musl-aarch64-termux.so"
		if [ ! -f "$src" ]; then
			log_error "Bundled musl loader not found at $src"
			return 1
		fi
		cp "$src" "$staging/ld-musl.so" &>>"$LOG_FILE" || return 1
		return 0
	fi

	local rel listing
	listing="$(curl -fsSL "https://dl-cdn.alpinelinux.org/alpine/$av/releases/$_OPENCODE_ALPINE_ARCH/" 2>/dev/null)"
	rel="$(echo "$listing" | grep -oE "alpine-minirootfs-[0-9][^\"'<>]*-${_OPENCODE_ALPINE_ARCH}\.tar\.gz" | sort -V | tail -1)"
	if [ -z "$rel" ]; then
		log_error "Could not resolve Alpine minirootfs for $_OPENCODE_ALPINE_ARCH ($av)"
		return 1
	fi
	if ! curl -fsSL -o "$OPENCODE_BUILD_DIR/mini.tgz" \
		"https://dl-cdn.alpinelinux.org/alpine/$av/releases/$_OPENCODE_ALPINE_ARCH/$rel" &>>"$LOG_FILE"; then
		log_error "Failed to download Alpine minirootfs $rel"
		return 1
	fi
	mkdir -p "$OPENCODE_BUILD_DIR/mini"
	if ! tar -xzf "$OPENCODE_BUILD_DIR/mini.tgz" -C "$OPENCODE_BUILD_DIR/mini" "lib/ld-musl-${_OPENCODE_ALPINE_ARCH}.so.1" &>>"$LOG_FILE" 2>&1 &&
		! tar -xzf "$OPENCODE_BUILD_DIR/mini.tgz" -C "$OPENCODE_BUILD_DIR/mini" "./lib/ld-musl-${_OPENCODE_ALPINE_ARCH}.so.1" &>>"$LOG_FILE"; then
		log_error "ld-musl not found in Alpine minirootfs $rel"
		return 1
	fi
	cp "$OPENCODE_BUILD_DIR/mini/lib/ld-musl-${_OPENCODE_ALPINE_ARCH}.so.1" "$staging/ld-musl.so" &>>"$LOG_FILE" || return 1
	return 0
}

# Download upstream + Alpine libs, assemble + patch the vendor dir in
# staging, smoke-test, then swap in atomically-ish (rollback on failure).
_opencode_build_vendor_impl() {
	_opencode_set_arch || return 1

	local tag
	tag="$(_get_latest_opencode_version)"
	if [ -z "$tag" ]; then
		log_error "Failed to fetch latest OpenCode version"
		return 1
	fi
	local version="${tag#v}"
	log_info "OpenCode upstream: $tag ($_OPENCODE_TARBALL)"

	mkdir -p "$(dirname "$LOG_FILE")" "$OPENCODE_DATA_DIR"
	rm -rf "$OPENCODE_BUILD_DIR" "$OPENCODE_STAGING_DIR"
	mkdir -p "$OPENCODE_BUILD_DIR" "$OPENCODE_STAGING_DIR"

	# Recover an interrupted swap (crash between the two renames).
	if [ ! -d "$OPENCODE_VENDOR_DIR" ] && [ -d "$OPENCODE_OLD_DIR" ]; then
		mv "$OPENCODE_OLD_DIR" "$OPENCODE_VENDOR_DIR" 2>>"$LOG_FILE" || true
	fi

	# 1) Official binary for this arch/libc (musl), verified.
	local url="https://github.com/anomalyco/opencode/releases/download/$tag/$_OPENCODE_TARBALL"
	if ! curl -fsSL "$url" -o "$OPENCODE_BUILD_DIR/oc.tgz" &>>"$LOG_FILE"; then
		log_error "Failed to download OpenCode binary from $url"
		return 1
	fi

	# SHA256SUMS shipped with the release: fail on mismatch, warn if absent.
	if curl -fsSL "https://github.com/anomalyco/opencode/releases/download/$tag/SHA256SUMS" \
		-o "$OPENCODE_BUILD_DIR/SHA256SUMS" &>>"$LOG_FILE"; then
		local expected actual
		expected="$(awk -v f="$_OPENCODE_TARBALL" '$2 == f {print $1}' "$OPENCODE_BUILD_DIR/SHA256SUMS" 2>/dev/null)"
		actual="$(sha256sum "$OPENCODE_BUILD_DIR/oc.tgz" 2>/dev/null | awk '{print $1}')"
		if [ -n "$expected" ] && [ -n "$actual" ] && [ "$expected" != "$actual" ]; then
			log_error "SHA256 mismatch for $_OPENCODE_TARBALL (expected $expected, got $actual)"
			return 1
		fi
		[ -n "$expected" ] && log_info "SHA256 verified for $_OPENCODE_TARBALL"
	else
		log_warn "SHA256SUMS not available for $tag — verifying gzip/ELF only"
	fi
	if ! gzip -t "$OPENCODE_BUILD_DIR/oc.tgz" &>>"$LOG_FILE"; then
		log_error "Downloaded OpenCode tarball is corrupt (gzip test failed)"
		return 1
	fi
	local tgz_size
	tgz_size="$(stat -c%s "$OPENCODE_BUILD_DIR/oc.tgz" 2>/dev/null || echo 0)"
	if [ "$tgz_size" -lt 10485760 ]; then
		log_error "Downloaded OpenCode tarball suspiciously small ($tgz_size bytes)"
		return 1
	fi

	mkdir -p "$OPENCODE_BUILD_DIR/oc"
	if ! tar -xzf "$OPENCODE_BUILD_DIR/oc.tgz" -C "$OPENCODE_BUILD_DIR/oc" &>>"$LOG_FILE"; then
		log_error "Failed to extract OpenCode binary"
		return 1
	fi
	if [ ! -f "$OPENCODE_BUILD_DIR/oc/opencode" ] || ! _opencode_verify_elf "$OPENCODE_BUILD_DIR/oc/opencode"; then
		log_error "OpenCode binary failed ELF verification for $_OPENCODE_ARCH"
		return 1
	fi

	# 2) Alpine musl runtime libs + patchelf (versions resolved dynamically).
	local av
	av="$(_opencode_alpine_version)"
	log_info "Alpine branch: $av ($_OPENCODE_ALPINE_ARCH)"

	local pkgname apkfile
	for pkgname in "libgcc" "libstdc%2B%2B" "patchelf"; do
		apkfile="$(_opencode_alpine_pkg "$pkgname" "$av")"
		if [ -z "$apkfile" ]; then
			log_error "Could not resolve Alpine package $pkgname ($av/$_OPENCODE_ALPINE_ARCH)"
			return 1
		fi
		if ! curl -fsSL -o "$OPENCODE_BUILD_DIR/$apkfile" \
			"https://dl-cdn.alpinelinux.org/alpine/$av/main/$_OPENCODE_ALPINE_ARCH/$apkfile" &>>"$LOG_FILE"; then
			log_error "Failed to download Alpine package $apkfile"
			return 1
		fi
		mkdir -p "$OPENCODE_BUILD_DIR/apk-$pkgname"
		if ! tar -xzf "$OPENCODE_BUILD_DIR/$apkfile" -C "$OPENCODE_BUILD_DIR/apk-$pkgname" &>>"$LOG_FILE" 2>&1; then
			log_error "Failed to extract Alpine package $apkfile"
			return 1
		fi
	done

	# 3) Assemble the staging vendor dir.
	local staging="$OPENCODE_STAGING_DIR"
	_opencode_stage_loader "$staging" "$av" || return 1
	cp "$OPENCODE_BUILD_DIR/oc/opencode" "$staging/opencode" &>>"$LOG_FILE" || return 1

	local stdlib_real
	stdlib_real="$(ls "$OPENCODE_BUILD_DIR/apk-libstdc%2B%2B/usr/lib/"libstdc++.so.6.* 2>/dev/null | sort -V | tail -1)"
	if [ -z "$stdlib_real" ]; then
		log_error "libstdc++.so.6.x not found in Alpine libstdc++ package"
		return 1
	fi
	cp "$stdlib_real" "$staging/$(basename "$stdlib_real")" &>>"$LOG_FILE" || return 1
	ln -sf "$(basename "$stdlib_real")" "$staging/libstdc++.so.6"
	cp "$OPENCODE_BUILD_DIR/apk-libgcc/usr/lib/libgcc_s.so.1" "$staging/libgcc_s.so.1" &>>"$LOG_FILE" || return 1
	cp "$OPENCODE_BUILD_DIR/apk-patchelf/usr/bin/patchelf" "$staging/patchelf" &>>"$LOG_FILE" || return 1
	ln -sf "ld-musl.so" "$staging/$_OPENCODE_LIBC"
	chmod +x "$staging/opencode" "$staging/ld-musl.so" "$staging/patchelf" \
		"$staging/$(basename "$stdlib_real")" "$staging/libgcc_s.so.1" 2>/dev/null || true

	# 4) Patches: interpreter (to the FINAL vendor path — staging is renamed
	#    there below) + /upgrade message text.
	_opencode_patch_interp "$staging" "$OPENCODE_VENDOR_DIR/ld-musl.so" || {
		log_error "Failed to patch OpenCode interpreter"
		return 1
	}
	_opencode_patch_messages "$staging/opencode"
	touch "$staging/.msg-patched" 2>/dev/null || true

	_opencode_ensure_dns

	# 5) Smoke-test staging through the loader (final interp path does not
	#    exist yet), then swap and smoke-test the real thing directly.
	if ! env -u LD_PRELOAD -u LD_PRELOAD_32BIT \
		"$staging/ld-musl.so" --library-path "$staging" \
		"$staging/opencode" --version &>>"$LOG_FILE"; then
		log_error "OpenCode smoke test failed in staging — previous install untouched"
		return 1
	fi

	rm -rf "$OPENCODE_OLD_DIR"
	if [ -d "$OPENCODE_VENDOR_DIR" ]; then
		mv "$OPENCODE_VENDOR_DIR" "$OPENCODE_OLD_DIR" &>>"$LOG_FILE" || return 1
	fi
	if ! mv "$staging" "$OPENCODE_VENDOR_DIR" &>>"$LOG_FILE"; then
		[ -d "$OPENCODE_OLD_DIR" ] && mv "$OPENCODE_OLD_DIR" "$OPENCODE_VENDOR_DIR" 2>/dev/null
		log_error "Failed to swap in OpenCode $version"
		return 1
	fi

	if ! env -u LD_PRELOAD -u LD_PRELOAD_32BIT LD_LIBRARY_PATH="$OPENCODE_VENDOR_DIR" \
		TMPDIR="${TMPDIR:-$HOME/.cache/opencode/tmp}" \
		"$OPENCODE_VENDOR_DIR/opencode" --version &>>"$LOG_FILE"; then
		log_error "Post-swap smoke test failed — rolling back"
		rm -rf "$OPENCODE_VENDOR_DIR"
		if [ -d "$OPENCODE_OLD_DIR" ]; then
			mv "$OPENCODE_OLD_DIR" "$OPENCODE_VENDOR_DIR" 2>/dev/null
		fi
		return 1
	fi

	rm -rf "$OPENCODE_OLD_DIR" "$OPENCODE_BUILD_DIR"
	# Drop leftovers of the pre-v2 layout (glibc binary lived at the data-dir
	# root, next to vendor/) once the new vendor dir is live.
	rm -f "$OPENCODE_DATA_DIR/opencode" "$OPENCODE_DATA_DIR/.install-method" 2>/dev/null || true
	log_success "OpenCode $version staged and verified"
	return 0
}

_opencode_create_wrapper() {
	local name="$1"
	local tpl="$CORE_PATH/tools/ai/opencode/bin/opencode.wrapper"
	if [ ! -f "$tpl" ]; then
		log_error "Wrapper template not found at $tpl"
		return 1
	fi
	mkdir -p "$PREFIX/bin"
	sed -e "s|__VENDOR_DIR__|$OPENCODE_VENDOR_DIR|g" \
		-e "s|__SELF_PATH__|$PREFIX/bin/$name|g" \
		"$tpl" >"$PREFIX/bin/$name" || return 1
	chmod +x "$PREFIX/bin/$name"
	return 0
}

# Default config (free model, Tab=agent switch) — installed only when the
# user has none; existing config is never overwritten.
_opencode_install_default_config() {
	local cfg_dir="$HOME/.config/opencode"
	mkdir -p "$cfg_dir" 2>/dev/null || return 0
	local f
	for f in opencode.json cli.json; do
		if [ ! -f "$cfg_dir/$f" ] && [ -f "$CORE_PATH/tools/ai/opencode/config/$f" ]; then
			cp "$CORE_PATH/tools/ai/opencode/config/$f" "$cfg_dir/$f" 2>/dev/null && \
				log_info "Installed default $cfg_dir/$f"
		fi
	done
	return 0
}

# Current-style vendor binary: PT_INTERP points at our bundled loader.
_opencode_vendor_is_current() {
	[ -x "$OPENCODE_VENDOR_DIR/opencode" ] || return 1
	[ -x "$OPENCODE_VENDOR_DIR/ld-musl.so" ] || return 1
	head -c 65536 "$OPENCODE_VENDOR_DIR/opencode" 2>/dev/null |
		LC_ALL=C grep -aqF "$OPENCODE_VENDOR_DIR/ld-musl.so"
}

# Current-style install: wrapper + current vendor binary. Anything else
# (old glibc helper, proot wrapper, old npm opencode2 shim) is the obsolete
# layout and gets migrated on reinstall.
_opencode_is_current_install() {
	local name="$1"
	[ -x "$PREFIX/bin/$name" ] || return 1
	_opencode_vendor_is_current
}

_opencode_install_variant() {
	local name="$1"
	mkdir -p "$(dirname "$LOG_FILE")" "$OPENCODE_DATA_DIR"

	if _opencode_is_current_install "$name"; then
		if timeout 15 "$PREFIX/bin/$name" --version &>>"$LOG_FILE"; then
			log_info "OpenCode ($name) is already installed"
			return 2
		fi
		log_warn "Existing $name install is not functional, reinstalling..."
	elif _opencode_vendor_is_current; then
		# Shared vendor binary already present (the other command name was
		# installed first): just add this wrapper, no re-download.
		log_info "OpenCode v2 binary already present — adding $name command"
		_opencode_create_wrapper "$name" || return 1
		_opencode_install_default_config
		if ! timeout 15 "$PREFIX/bin/$name" --version &>>"$LOG_FILE"; then
			log_error "$name verification failed — check $LOG_FILE"
			return 1
		fi
		log_success "OpenCode v2 installed ($name)"
		return 0
	elif [ -e "$PREFIX/bin/$name" ]; then
		log_warn "Existing $name install uses the obsolete layout — migrating to OpenCode v2 (musl, patched)"
	fi

	_opencode_install_deps || return 1
	loading "Installing OpenCode v2" _opencode_build_vendor_impl || return 1
	_opencode_create_wrapper "$name" || return 1
	_opencode_install_default_config

	if ! timeout 15 "$PREFIX/bin/$name" --version &>>"$LOG_FILE"; then
		log_error "$name verification failed — check $LOG_FILE"
		return 1
	fi

	log_success "OpenCode v2 installed ($name)"
	return 0
}

_opencode_uninstall_impl() {
	local name="$1"
	rm -f "$PREFIX/bin/$name"
	rm -rf "$OPENCODE_DATA_DIR"

	# Legacy npm install from the old --opencode2 installer (@opencode-ai/cli).
	if [ "$name" = "opencode2" ] && [ -d "$PREFIX/lib/node_modules/@opencode-ai/cli" ] && command -v npm &>/dev/null; then
		timeout 120 npm uninstall -g "@opencode-ai/cli" &>>"$LOG_FILE" || true
	fi

	# Legacy proot-distro install (pre-v2 installer): binary in the Ubuntu rootfs.
	local ubuntu_root
	ubuntu_root="$(_opencode_detect_ubuntu_root)"
	if [ -n "$ubuntu_root" ] && [ -d "$ubuntu_root/root/.opencode" ]; then
		rm -rf "$ubuntu_root/root/.opencode"
		if [ -f "$ubuntu_root/root/.bashrc" ]; then
			sed -i '/# opencode$/d; /export PATH=\/root\/.opencode\/bin/d' \
				"$ubuntu_root/root/.bashrc" 2>/dev/null || true
		fi
	fi
	return 0
}

_opencode_uninstall_variant() {
	local name="$1" other="opencode"
	[ "$name" = "opencode" ] && other="opencode2"

	_walkie_remove_wrapper "$name"
	mkdir -p "$(dirname "$LOG_FILE")"

	if [ ! -f "$PREFIX/bin/$name" ] && [ ! -x "$OPENCODE_VENDOR_DIR/opencode" ]; then
		log_warn "OpenCode ($name) is not installed"
		return 1
	fi

	# Both commands share one vendor binary: removing one name only drops
	# its wrapper while the other command still points at the vendor dir.
	if [ -f "$PREFIX/bin/$other" ]; then
		rm -f "$PREFIX/bin/$name"
		log_info "Removed $name — shared OpenCode v2 binary kept for $other"
		log_success "OpenCode ($name) uninstalled"
		return 0
	fi

	confirm_remove_configs "OpenCode" \
		"$HOME/.config/opencode" \
		"$HOME/.local/share/opencode" \
		"$HOME/.local/state/opencode" \
		"$HOME/.cache/opencode"

	loading "Uninstalling OpenCode" _opencode_uninstall_impl "$name"
	local rc=$?
	[ "$rc" -eq 0 ] && log_success "OpenCode ($name) uninstalled"
	return $rc
}

_opencode_update_impl() {
	local name="$1" other="opencode"
	[ "$name" = "opencode" ] && other="opencode2"

	local other_existed=0
	[ -f "$PREFIX/bin/$other" ] && other_existed=1

	# Already run inside `loading`; call the deps impl directly (no nesting).
	_opencode_install_deps_impl || return 1
	_opencode_build_vendor_impl || return 1

	_opencode_create_wrapper "$name" || return 1
	if [ "$other_existed" -eq 1 ]; then
		_opencode_create_wrapper "$other" || return 1
	fi

	if ! timeout 15 "$PREFIX/bin/$name" --version &>>"$LOG_FILE"; then
		log_error "$name verification failed after update — check $LOG_FILE"
		return 1
	fi
	return 0
}

_opencode_do_update() {
	local name="$1"
	loading "Updating OpenCode v2" _opencode_update_impl "$name"
}

install_opencode() {
	_opencode_install_variant opencode
}

uninstall_opencode() {
	_opencode_uninstall_variant opencode
}

_update_opencode() {
	_opencode_do_update opencode
}

update_opencode() {
	_check_update_needed "OpenCode" "$(_get_installed_version opencode)" "$(_get_remote_github_version anomalyco/opencode)" _update_opencode
}

reinstall_opencode() {
	uninstall_opencode
	install_opencode
}
