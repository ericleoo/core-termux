#!/data/data/com.termux/files/usr/bin/bash

# ============================================================
# Experimental native Blood on Termux (Android/Bionic).
#
# Blood's official release toolchain is glibc-only, so the default
# `--blood` installer runs it in proot-distro Ubuntu. This module
# cross-builds the open-source Blood compiler for Android/Termux
# using the proot Blood compiler as the bootstrap seed and Termux's
# own clang/lld as the Android linker, then seals a native std-store.
#
# The resulting `blood` binary is a normal Android bionic executable
# and runs natively on Termux without proot-distro.
#
# Requirements: ~8 GB free RAM and ~3 GB temporary disk during the
# first build (10-20 minutes). The proot seed remains only as a
# bootstrap dependency.
# ============================================================

import "@/utils/log"
import "@/utils/version"
import "@/utils/uninstall"
import "@/tools/lang/blood/proot-env"

LOG_FILE="${LOG_FILE:-$CORE_CACHE/install_lang.log}"

BLOOD_NATIVE_DIR="${CORE_DATA:-$HOME/.local/share/core-termux-data}/blood-native"
BLOOD_NATIVE_TOOLCHAIN="$BLOOD_NATIVE_DIR/toolchain"
BLOOD_NATIVE_NDK="$BLOOD_NATIVE_DIR/ndk"
BLOOD_NATIVE_PREBUILT="$BLOOD_NATIVE_NDK/toolchains/llvm/prebuilt/linux-x86_64"
BLOOD_NATIVE_WRAPPER_MARKER="# core-termux native Blood wrapper"

# ===== DETECTION =====

_blood_native_wrapper_is_native() {
	[[ -f "$PREFIX/bin/blood" ]] &&
		grep -qF "$BLOOD_NATIVE_WRAPPER_MARKER" "$PREFIX/bin/blood" 2>/dev/null
}

_blood_native_installed() {
	[[ -x "$BLOOD_NATIVE_TOOLCHAIN/blood" ]] &&
		[[ -d "$BLOOD_NATIVE_TOOLCHAIN/std-store" ]] &&
		[[ -x "$BLOOD_NATIVE_PREBUILT/bin/clang" ]] &&
		_blood_native_wrapper_is_native
}

_blood_native_installed_version() {
	if ! _blood_native_installed; then
		echo ""
		return 1
	fi
	local out
	out=$("$PREFIX/bin/blood" -V 2>/dev/null) || {
		echo ""
		return 1
	}
	echo "$out" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

# ===== ANDROID NDK SHIM =====
#
# Blood's android-arm64 target expects the Android NDK layout
# (<ndk>/toolchains/llvm/prebuilt/<host>/bin/{clang,ld.lld} and
# sysroot/usr/include + API 28 crt/libunwind). Termux already has a
# native Android clang/lld and bionic headers/libraries, so we build
# a tiny compatibility shim around them instead of downloading the
# multi-GB NDK (which is x86_64-host only anyway).

_blood_native_setup_ndk() {
	local prebuilt="$BLOOD_NATIVE_PREBUILT"
	local api_dir="$prebuilt/sysroot/usr/lib/aarch64-linux-android/28"
	local lib

	rm -rf "$BLOOD_NATIVE_NDK"
	mkdir -p "$prebuilt/bin" "$api_dir" || return 1
	ln -s "$PREFIX/include" "$prebuilt/sysroot/usr/include" || return 1

	for lib in "$PREFIX"/lib/crt* "$PREFIX"/lib/libunwind.a; do
		if [ -e "$lib" ]; then
			ln -sf "$lib" "$api_dir/$(basename "$lib")"
		fi
	done

	cat >"$prebuilt/bin/clang" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
exec "$PREFIX/bin/clang" "\$@"
EOF

	chmod 0755 "$prebuilt/bin/clang" || return 1
	_blood_native_write_ld_wrapper plain
}

# Write the fake NDK ld.lld wrapper. "shim" appends the tiny Bionic
# compatibility object needed only while linking the Blood compiler
# itself (dlinfo is glibc-only; Termux uses Blood's external-clang path).
_blood_native_write_ld_wrapper() {
	local mode="$1"
	if [ "$mode" = "shim" ]; then
		cat >"$BLOOD_NATIVE_PREBUILT/bin/ld.lld" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
exec "$PREFIX/bin/ld.lld" "\$@" "$BLOOD_NATIVE_NDK/shim.o"
EOF
	else
		cat >"$BLOOD_NATIVE_PREBUILT/bin/ld.lld" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
exec "$PREFIX/bin/ld.lld" "\$@"
EOF
	fi
	chmod 0755 "$BLOOD_NATIVE_PREBUILT/bin/ld.lld" || return 1
}

_blood_native_compile_shim() {
	local shim_c="$BLOOD_NATIVE_NDK/shim.c"
	cat >"$shim_c" <<'EOF'
/* Blood's libLLVM loader calls glibc dlinfo; on Android we use the
   external clang backend, so returning -1 keeps the symbol linked. */
int dlinfo(void *handle, int request, void *info) {
    (void)handle;
    (void)request;
    (void)info;
    return -1;
}
EOF

	"$BLOOD_NATIVE_PREBUILT/bin/clang" \
		--target=aarch64-linux-android28 \
		--sysroot="$BLOOD_NATIVE_PREBUILT/sysroot" \
		-fPIC -O2 -c "$shim_c" -o "$BLOOD_NATIVE_NDK/shim.o" \
		&>>"$LOG_FILE"
}

_blood_native_patch_hardlink() {
	local src="$1"
	local fs_file="$src/std/sys/fs.blood"
	local helper="$src/.blood-noreplace.awk"

	if [ ! -f "$fs_file" ]; then
		log_error "Blood source is missing std/sys/fs.blood"
		return 1
	fi
	if grep -qF 'core-termux-bionic-publish' "$fs_file"; then
		return 0
	fi
	if ! grep -q '^priv fn fs_copy_publish_host(' "$fs_file"; then
		log_error "Could not find fs_copy_publish_host in std/sys/fs.blood"
		log_info "Blood changed its file-publish internals; the Termux patch needs updating"
		return 1
	fi

	# Upstream rearranges the FailIfExists publish path between releases
	# (link+unlink, then renameat2 with a link fallback), so replace the
	# whole function instead of matching one exact block.
	cat >"$helper" <<'AWK'
BEGIN {
  np = 0
  p[++np] = "priv fn fs_copy_publish_host(tmp: str, to: str, overwrite: std.sys.CopyOverwrite) needs { std.os.Libc } fails { std.sys.IoError } {"
  p[++np] = "    // core-termux-bionic-publish: Android/Termux app data denies link(2)"
  p[++np] = "    // with EACCES/EPERM, so FailIfExists publishes with a checked rename."
  p[++np] = "    if overwrite is std.sys.CopyOverwrite.Replace {"
  p[++np] = "        try {"
  p[++np] = "            std.os.rename(tmp, to)?"
  p[++np] = "        } catch {"
  p[++np] = "            std.os.Errno { code } => fail fs_copy_errno(code, to),"
  p[++np] = "        }"
  p[++np] = "        return"
  p[++np] = "    }"
  p[++np] = "    let exists: bool = try {"
  p[++np] = "        let _ = std.os.lstat(to)?"
  p[++np] = "        true"
  p[++np] = "    } catch {"
  p[++np] = "        std.os.Errno { code } => if code == std.os.ENOENT { false } else { fail fs_copy_errno(code, to) },"
  p[++np] = "    };"
  p[++np] = "    if exists { fail std.sys.io(std.sys.IoKind.Exists, to) }"
  p[++np] = "    try {"
  p[++np] = "        std.os.rename(tmp, to)?"
  p[++np] = "    } catch {"
  p[++np] = "        std.os.Errno { code } => fail fs_copy_errno(code, to),"
  p[++np] = "    }"
  p[++np] = "}"
}
{
  if (skip) {
    if ($0 == "}") { skip = 0 }
    next
  }
  if (!done && $0 ~ /^priv fn fs_copy_publish_host\(/) {
    for (i = 1; i <= np; i++) print p[i]
    skip = 1
    done = 1
    next
  }
  print
}
AWK

	if ! awk -f "$helper" "$fs_file" >"$fs_file.tmp" || ! mv "$fs_file.tmp" "$fs_file"; then
		rm -f "$helper" "$fs_file.tmp"
		log_error "Could not apply the Termux hard-link compatibility patch"
		return 1
	fi
	rm -f "$helper"
	if ! grep -qF 'core-termux-bionic-publish' "$fs_file" ||
		[ "$(grep -c '^priv fn fs_copy_publish_host(' "$fs_file")" -ne 1 ]; then
		log_error "Could not apply the Termux hard-link compatibility patch"
		return 1
	fi
	return 0
}

_blood_native_patch_private_tmp() {
	local src="$1"
	local worker_file="$src/compiler/dev/worker.blood"

	if [ ! -f "$worker_file" ]; then
		log_error "Blood source is missing compiler/dev/worker.blood"
		return 1
	fi
	if grep -qF 'core-termux-bionic-tmp' "$worker_file"; then
		return 0
	fi
	if ! grep -qF '    "/tmp/$prefix-$uid"' "$worker_file"; then
		log_error "Could not find private worker dir path in compiler/dev/worker.blood"
		log_info "Blood changed its private directory internals; the Termux patch needs updating"
		return 1
	fi

	# Android does not let app UIDs create entries in /tmp (shell-owned 0771).
	# Redirect Blood's per-UID private worker dirs (locks, cache, dev sockets)
	# to Termux's own app-writable temp directory.
	if ! awk -v tmp="$PREFIX/tmp" '
		$0 == "    \"/tmp/$prefix-$uid\"" {
			print "    // core-termux-bionic-tmp: Android apps cannot create directories in /tmp"
			print "    \"" tmp "/$prefix-$uid\""
			next
		}
		{ print }
	' "$worker_file" >"$worker_file.tmp" || ! mv "$worker_file.tmp" "$worker_file"; then
		rm -f "$worker_file.tmp"
		log_error "Could not apply the Termux private temp directory patch"
		return 1
	fi
	if ! grep -qF 'core-termux-bionic-tmp' "$worker_file" ||
		! grep -qF "\"$PREFIX/tmp/\$prefix-\$uid\"" "$worker_file"; then
		log_error "Could not apply the Termux private temp directory patch"
		return 1
	fi
	return 0
}

_blood_native_patch_link_fallback() {
	local src="$1"
	local run_file="$src/compiler/drive/cli/run.blood"

	if [ ! -f "$run_file" ]; then
		log_error "Blood source is missing compiler/drive/cli/run.blood"
		return 1
	fi
	if grep -qF 'core-termux-bionic-link' "$run_file"; then
		return 0
	fi
	if ! grep -qF 'priv fn run_link_fallback_errno(code: i32) -> bool {' "$run_file"; then
		log_error "Could not find run_link_fallback_errno in compiler/drive/cli/run.blood"
		log_info "Blood changed its private binary staging internals; the Termux patch needs updating"
		return 1
	fi

	# Android/Termux app data denies link(2) with EACCES, not EPERM/EXDEV.
	# Treat EACCES like the other unsupported-hard-link errors so run staging
	# falls back to the private copy path instead of refusing to run.
	if ! awk '
		!done && $0 == "    code == std.os.EXDEV" {
			print "    // core-termux-bionic-link: Android/Termux denies link(2) with EACCES"
			print "    if code == std.os.EACCES { return true }"
			print
			done = 1
			next
		}
		{ print }
		END { if (!done) exit 1 }
	' "$run_file" >"$run_file.tmp" || ! mv "$run_file.tmp" "$run_file"; then
		rm -f "$run_file.tmp"
		log_error "Could not apply the Termux link fallback patch"
		return 1
	fi
	if ! grep -qF 'core-termux-bionic-link' "$run_file"; then
		log_error "Could not apply the Termux link fallback patch"
		return 1
	fi
	return 0
}

_blood_native_patch_source() {
	local src="$1"
	local fd_file="$src/std/os/fd.blood"

	# Bionic's faccessat rejects glibc's nonzero AT_EACCESS flag with
	# EINVAL (its <fcntl.h> defines AT_EACCESS as 0). Blood's file
	# probe passes 512 on Linux, so use 0 for the Termux compiler.
	if [ ! -f "$fd_file" ]; then
		log_error "Blood source is missing std/os/fd.blood"
		return 1
	fi
	if grep -q 'if std.os.linux() { 512 } else { 16 }' "$fd_file"; then
		sed -i 's/pub const std.os.AT_EACCESS: i32 = if std.os.linux() { 512 } else { 16 };/pub const std.os.AT_EACCESS: i32 = if std.os.linux() { 0 } else { 16 };/' "$fd_file"
	fi
	if ! grep -q 'if std.os.linux() { 0 } else { 16 }' "$fd_file"; then
		log_error "Could not apply the Termux AT_EACCESS compatibility patch"
		return 1
	fi
	_blood_native_patch_hardlink "$src" || return 1
	_blood_native_patch_private_tmp "$src" || return 1
	_blood_native_patch_link_fallback "$src" || return 1
	return 0
}

# ===== BOOTSTRAP SEED =====

_blood_native_seed_version() {
	local out
	out=$(_blood_proot_login bash -lc '/root/.blood/bin/blood -V' 2>/dev/null) || return 1
	echo "$out" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}

_blood_native_ensure_seed() {
	mkdir -p "$(dirname "$LOG_FILE")"
	_blood_ensure_proot_env || return 1
	_blood_ensure_ubuntu_deps_impl || {
		log_error "Failed to install Blood bootstrap dependencies in Ubuntu (see $LOG_FILE)"
		return 1
	}
	log_info "Ensuring Blood bootstrap compiler in proot-distro ubuntu"
	if ! _blood_run_upstream_install; then
		log_error "Failed to install/update the Blood bootstrap compiler (see $LOG_FILE)"
		return 1
	fi
	return 0
}

# ===== BUILD & INSTALL =====

_blood_native_fetch_source() {
	local version="$1"
	local dest="$2"
	local tarball="$dest.tar.gz"

	if ! curl -fsSL "https://github.com/anomalyco/blood/archive/refs/tags/v${version}.tar.gz" -o "$tarball" &>>"$LOG_FILE"; then
		log_error "Could not download Blood v${version} source (see $LOG_FILE)"
		return 1
	fi
	mkdir -p "$dest" || return 1
	if ! tar -xzf "$tarball" -C "$dest" --strip-components=1 &>>"$LOG_FILE"; then
		log_error "Could not extract Blood source (see $LOG_FILE)"
		return 1
	fi
	rm -f "$tarball"
	[ -f "$dest/package.blood" ] && [ -d "$dest/compiler" ] && [ -d "$dest/std" ] || {
		log_error "Extracted Blood source is incomplete"
		return 1
	}
	return 0
}

_blood_native_build_compiler() {
	local src="$1"
	local db="$2"
	local out_bin="$3"
	local jobs="${BLOOD_NATIVE_JOBS:-2}"

	log_info "Cross-building Blood compiler for Android/Termux (${jobs} job(s))"
	if ! proot-distro login ubuntu \
		--work-dir "$src" \
		-e BLOOD_CC="$BLOOD_NATIVE_PREBUILT/bin/clang" \
		-e BLOOD_JOBS="$jobs" \
		-e BLOOD_OBJ_CACHE=0 \
		-- /root/.blood/bin/blood --db "$db" \
		build --target android-arm64 blood.drive.main -o "$out_bin" \
		&>>"$LOG_FILE"; then
		log_error "Native Blood compiler build failed (see $LOG_FILE)"
		return 1
	fi
	[ -x "$out_bin" ] || {
		log_error "Native Blood compiler was not produced"
		return 1
	}
	return 0
}

_blood_native_build_std_store() {
	local src="$1"
	local db="$2"
	local store="$3"
	local jobs="${BLOOD_NATIVE_JOBS:-2}"

	log_info "Sealing native std-store with the new compiler"
	if ! (
		cd "$src" &&
			env -u LD_PRELOAD \
				BLOOD_NATIVE_TARGET=android-arm64 \
				ANDROID_NDK_HOME="$BLOOD_NATIVE_NDK" \
				BLOOD_JOBS="$jobs" \
				"$BLOOD_NATIVE_TOOLCHAIN/blood" --db "$db" \
				build --std-store "$store"
	) &>>"$LOG_FILE"; then
		log_error "Native std-store build failed (see $LOG_FILE)"
		return 1
	fi
	[ -f "$store/sysroot.k2" ] || {
		log_error "Native std-store is incomplete"
		return 1
	}
	return 0
}

# Stage the read-only payloads a release archive carries beside the binary:
# <root>/share/guide (`blood guide <topic>`, `blood guide list`, `blood guide
# upgrading`), <root>/share/skill (the agent skill) and <root>/share/migrations
# (`blood rewrite --to` composes its to-*.blood files). Without the guide the
# toolchain answers "no installed guide directory found"; without the
# migrations, rewrite answers "no bundled migrations directory found".
_blood_native_stage_share() {
	local src="$1"
	local share="$BLOOD_NATIVE_TOOLCHAIN/share"
	local guide="$src/docs/guide"
	local skill="$src/skills/blood"
	local migrations="$src/releases/migrations"

	rm -rf "$share"
	mkdir -p "$share" || return 1

	if [ -d "$guide" ]; then
		if ! cp -R "$guide" "$share/guide" &>>"$LOG_FILE"; then
			log_error "Could not stage Blood's guide topics into $share/guide (see $LOG_FILE)"
			return 1
		fi
	else
		log_warn "Blood source has no docs/guide; skipping the installed guide topics"
	fi

	if [ -d "$skill" ]; then
		if ! cp -R "$skill" "$share/skill" &>>"$LOG_FILE"; then
			log_error "Could not stage the Blood agent skill into $share/skill (see $LOG_FILE)"
			return 1
		fi
		# Keep the user-level skill copy in step with the compiler pin so it
		# does not drift (the skill is not committed to projects).
		mkdir -p "$HOME/.agents/skills" || return 1
		rm -rf "$HOME/.agents/skills/blood"
		if ! cp -R "$skill" "$HOME/.agents/skills/blood" &>>"$LOG_FILE"; then
			log_warn "Could not refresh the user-level Blood skill in $HOME/.agents/skills/blood"
		fi
	else
		log_warn "Blood source has no skills/blood; skipping the agent skill"
	fi

	if [ -d "$migrations" ]; then
		if ! cp -R "$migrations" "$share/migrations" &>>"$LOG_FILE"; then
			log_error "Could not stage Blood's release migrations into $share/migrations (see $LOG_FILE)"
			return 1
		fi
		# Blood refuses to read group/world-writable migration files.
		chmod -R go-w "$share/migrations" || return 1
	else
		log_warn "Blood source has no releases/migrations; blood rewrite --to will have no bundled migrations"
	fi
	return 0
}

_blood_native_write_wrapper() {
	cat >"$PREFIX/bin/blood" <<EOF
#!/data/data/com.termux/files/usr/bin/bash
$BLOOD_NATIVE_WRAPPER_MARKER (Android/Termux)
export BLOOD_NATIVE_TARGET=android-arm64
export ANDROID_NDK_HOME="$BLOOD_NATIVE_NDK"
export TMPDIR="$PREFIX/tmp"
exec "$BLOOD_NATIVE_TOOLCHAIN/blood" "\$@"
EOF
	chmod 0755 "$PREFIX/bin/blood"
}

_blood_native_build_body() {
	local build_dir="$1"
	local src="$build_dir/src"
	local db="$build_dir/db"
	local std_db="$build_dir/std-db"
	local seed_version

	_blood_native_ensure_seed || return 1
	seed_version="$(_blood_native_seed_version)"
	if [ -z "$seed_version" ]; then
		log_error "Could not determine Blood bootstrap version"
		return 1
	fi
	log_info "Building Blood v${seed_version} from source for Android/Termux"
	log_warn "This needs ~8 GB free RAM and can take 10-20 minutes"

	_blood_native_fetch_source "$seed_version" "$src" || return 1
	_blood_native_patch_source "$src" || return 1
	_blood_native_setup_ndk || {
		log_error "Failed to prepare the Termux clang/lld NDK shim"
		return 1
	}
	_blood_native_compile_shim || {
		log_error "Failed to compile the Bionic compatibility shim"
		return 1
	}
	_blood_native_write_ld_wrapper shim || return 1

	mkdir -p "$BLOOD_NATIVE_TOOLCHAIN"
	_blood_native_build_compiler "$src" "$db" "$BLOOD_NATIVE_TOOLCHAIN/blood" || return 1
	if ! env -u LD_PRELOAD "$BLOOD_NATIVE_TOOLCHAIN/blood" -V &>>"$LOG_FILE"; then
		log_error "Built Blood compiler does not run on Termux"
		return 1
	fi

	# The compiler itself is linked; user programs do not need the shim.
	_blood_native_write_ld_wrapper plain || return 1
	rm -f "$BLOOD_NATIVE_NDK/shim.c" "$BLOOD_NATIVE_NDK/shim.o"

	rm -rf "$BLOOD_NATIVE_TOOLCHAIN/std-store"
	_blood_native_build_std_store "$src" "$std_db" "$BLOOD_NATIVE_TOOLCHAIN/std-store" || return 1
	_blood_native_stage_share "$src" || return 1
	_blood_native_write_wrapper || {
		log_error "Failed to write $PREFIX/bin/blood wrapper"
		return 1
	}

	local version
	version="$(_blood_native_installed_version)"
	if [ -z "$version" ]; then
		log_error "Bionic Blood verification failed"
		return 1
	fi
	log_success "Blood v${version} (native Android/Termux) installed at $BLOOD_NATIVE_TOOLCHAIN"
	return 0
}

_blood_native_install_impl() {
	mkdir -p "$(dirname "$LOG_FILE")" "$HOME/.cache" || return 1
	local build_dir
	build_dir=$(mktemp -d "$HOME/.cache/core-termux-blood-native.XXXXXX") || {
		log_error "Could not create a temporary build directory"
		return 1
	}
	_blood_native_build_body "$build_dir"
	local rc=$?
	rm -rf "$build_dir"
	return $rc
}

# ===== UNINSTALL =====

_blood_native_uninstall_impl() {
	if [ -d "$BLOOD_NATIVE_DIR" ]; then
		rm -rf "$BLOOD_NATIVE_DIR"
		log_success "Removed native Blood toolchain $BLOOD_NATIVE_DIR"
	fi
	return 0
}

# ===== UPDATE =====

_blood_native_update_do() {
	mkdir -p "$HOME/.cache"
	local build_dir
	build_dir=$(mktemp -d "$HOME/.cache/core-termux-blood-native.XXXXXX") || return 1
	_blood_native_build_body "$build_dir"
	local rc=$?
	rm -rf "$build_dir"
	return $rc
}

_blood_native_update_impl() {
	loading "Updating Blood (native)" _blood_native_update_do
}
