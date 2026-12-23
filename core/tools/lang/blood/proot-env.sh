#!/data/data/com.termux/files/usr/bin/bash

# ============================================================
# proot-env.sh — shared helpers for running Blood on Termux.
#
# Blood's prebuilt toolchain is a glibc Linux ARM64 binary. It
# cannot run directly on Termux's Bionic libc, and it cannot be
# patched with patchelf/glibc-runner either: Blood authenticates
# the standard-library store (std-store/sysroot.k2) against the
# exact compiler image, so modifying the executable breaks the
# compiler/std-store match. The only reliable path on Termux is
# to run the unmodified binary inside a real glibc Linux userland
# via proot-distro Ubuntu, and expose a wrapper on the host PATH.
#
# Public surface:
#   _blood_proot_login [CMD...]       -> run a command inside ubuntu
#   _blood_ensure_proot_env           -> install proot-distro + ubuntu
#   _blood_proot_installed            -> true if ubuntu is provisioned
#   _blood_installed_via_proot        -> true if wrapper + binary exist
#   _blood_wrapper_path               -> host path of the wrapper
#   _blood_install_wrapper            -> write $PREFIX/bin/blood
#   _blood_remove_wrapper             -> delete $PREFIX/bin/blood
#   _blood_installed_version          -> print installed Blood version
# ============================================================

import "@/utils/log"

_BLOOD_PROOT_DISTRO="ubuntu"
_BLOOD_BIN_IN_PROOT="/root/.blood/bin/blood"

# Run a command inside the proot-distro Ubuntu environment.
# Usage: _blood_proot_login [CMD...]
_blood_proot_login() {
	proot-distro login "$_BLOOD_PROOT_DISTRO" -- "$@"
}

# Install proot-distro + Ubuntu if missing. No-op otherwise.
_blood_ensure_proot_env() {
	mkdir -p "$(dirname "$LOG_FILE")"

	if ! command -v proot-distro &>/dev/null; then
		log_info "Installing proot-distro (required to run Blood on Termux)"
		if ! yes | pkg install proot-distro &>>"$LOG_FILE"; then
			log_error "Failed to install proot-distro"
			return 1
		fi
		log_success "proot-distro installed"
	fi

	if ! _blood_proot_installed; then
		log_info "Provisioning ${_BLOOD_PROOT_DISTRO} proot environment (~200 MB, one-time)"
		if ! proot-distro install "$_BLOOD_PROOT_DISTRO" &>>"$LOG_FILE"; then
			log_error "Failed to install ${_BLOOD_PROOT_DISTRO} proot"
			return 1
		fi
		log_success "${_BLOOD_PROOT_DISTRO} proot installed"
	fi

	return 0
}

# True if the proot-distro Ubuntu container is provisioned.
_blood_proot_installed() {
	if ! command -v proot-distro &>/dev/null; then
		return 1
	fi
	# `proot-distro list` writes to STDERR (not stdout). Match either
	# the active "  * " marker or the inactive "    " prefix.
	proot-distro list 2>&1 >/dev/null \
		| grep -qE '^[[:space:]]*\*?[[:space:]]+'"${_BLOOD_PROOT_DISTRO}"'$'
}

# True if the Blood binary exists inside the Ubuntu container.
_blood_binary_in_proot() {
	_blood_proot_installed &&
		_blood_proot_login test -x "$_BLOOD_BIN_IN_PROOT" &>/dev/null
}

# True if the host wrapper currently points at the proot-distro compiler.
_blood_proot_wrapper_is_installed() {
	[[ -x "$(_blood_wrapper_path)" ]] &&
		grep -qF '# core-termux wrapper: forwards to the Blood compiler inside proot-distro' "$(_blood_wrapper_path)" 2>/dev/null
}

# True if the host wrapper points at the proot compiler and the in-proot binary exists.
_blood_installed_via_proot() {
	_blood_proot_wrapper_is_installed && _blood_binary_in_proot
}

_blood_wrapper_path() {
	echo "$PREFIX/bin/blood"
}

# Write a tiny wrapper at $PREFIX/bin/blood that delegates to the
# compiler inside the proot env. The wrapper preserves $PWD (so
# `blood new/check/test/run` work on host project directories),
# forwards stdin/stdout/stderr, and preserves exit codes.
_blood_install_wrapper() {
	local wrapper
	wrapper="$(_blood_wrapper_path)"

	# IMPORTANT: invoke the compiler by its absolute path inside
	# Ubuntu (/root/.blood/bin/blood), not by name. proot-distro
	# login bind-mounts $PREFIX/bin into /usr/bin, so a bare `blood`
	# inside Ubuntu resolves back to THIS wrapper, causing infinite
	# recursion and proot-distro's "attempted to run proot-distro in
	# a proot session" refusal.
	cat >"$wrapper" <<'EOF'
#!/data/data/com.termux/files/usr/bin/bash
# core-termux wrapper: forwards to the Blood compiler inside proot-distro
# ubuntu. Blood's prebuilt toolchain is a glibc Linux binary and its
# compiler image is authenticated against std-store/sysroot.k2, so it
# must execute unmodified in a real glibc userland.
#
# We MUST invoke the compiler by its absolute path inside Ubuntu
# (/root/.blood/bin/blood). proot-distro login bind-mounts $PREFIX/bin
# into /usr/bin, so a bare `blood` would resolve back to this wrapper
# and recurse forever.
exec proot-distro login ubuntu --work-dir "$PWD" -- /root/.blood/bin/blood "$@"
EOF
	chmod 0755 "$wrapper"
}

# Remove the host-side wrapper. Safe to call multiple times.
_blood_remove_wrapper() {
	local wrapper
	wrapper="$(_blood_wrapper_path)"
	if [[ -e "$wrapper" ]]; then
		rm -f "$wrapper"
	fi
}

# Detect the installed Blood version by running `blood -V`
# through the wrapper. Returns "" if the binary is missing or the
# command fails.
_blood_installed_version() {
	if ! _blood_installed_via_proot; then
		echo ""
		return 1
	fi
	local out
	out=$("$(_blood_wrapper_path)" -V 2>/dev/null) || {
		echo ""
		return 1
	}
	# Upstream prints: "blood 0.0.19 (#834b4810, store vintage #...)"
	echo "$out" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1
}
