#!/data/data/com.termux/files/usr/bin/bash

import "@/utils/log"
import "@/utils/version"
import "@/utils/uninstall"
import "@/tools/lang/blood/proot-env"

LOG_FILE="$CORE_CACHE/install_lang.log"

# ===== UBUNTU DEPENDENCIES =====
#
# Blood needs Clang 16+ and lld to link binaries. Termux's clang targets
# Bionic/Android and ships no glibc crt objects or libgcc, so we install
# Ubuntu's clang + lld inside the proot environment instead.

_blood_ensure_ubuntu_deps_impl() {
	mkdir -p "$(dirname "$LOG_FILE")"
	_blood_proot_login bash -lc '
		set -e
		export DEBIAN_FRONTEND=noninteractive
		need=0
		for bin in curl tar gzip sha256sum clang ld.lld; do
			if ! command -v "$bin" >/dev/null 2>&1; then
				need=1
			fi
		done
		if [ ! -f /etc/ssl/certs/ca-certificates.crt ]; then
			need=1
		fi
		if [ "$need" -eq 1 ]; then
			apt-get update -qq
			apt-get install -y -qq curl ca-certificates tar gzip clang lld
			update-ca-certificates >/dev/null 2>&1 || true
		fi
	' &>>"$LOG_FILE"
}

# ===== UPSTREAM INSTALLER =====

_blood_run_upstream_install() {
	_blood_proot_login bash -lc '
		set -e
		export PATH="/root/.blood/bin:$PATH"
		cd /tmp
		rm -f /tmp/blood-install.sh
		curl -fsSL https://github.com/anomalyco/blood/raw/HEAD/tools/install/install.sh -o /tmp/blood-install.sh
		sh /tmp/blood-install.sh
		rm -f /tmp/blood-install.sh
	' &>>"$LOG_FILE"
}

# ===== VERSION DETECTION =====

_get_blood_remote_version() {
	_get_remote_github_version "anomalyco/blood"
}

# ===== MAIN INSTALL =====

_blood_install_impl() {
	mkdir -p "$(dirname "$LOG_FILE")"

	_blood_ensure_proot_env || return 1
	_blood_ensure_ubuntu_deps_impl || {
		log_error "Failed to install Blood build dependencies in Ubuntu (see $LOG_FILE)"
		return 1
	}

	log_info "Running upstream Blood installer inside proot-distro"
	if ! _blood_run_upstream_install; then
		log_error "Upstream Blood installer failed (see $LOG_FILE)"
		return 1
	fi

	_blood_install_wrapper || return 1

	local version
	version="$(_blood_installed_version)"
	if [ -z "$version" ]; then
		log_error "Blood verification failed"
		return 1
	fi

	log_success "Blood v${version} installed and wrapped at $PREFIX/bin/blood"
	return 0
}

install_blood() {
	if _blood_installed_via_proot; then
		log_info "Blood is already installed"
		return 2
	fi

	# Surface why proot-distro is required up front, before provisioning
	# the Ubuntu rootfs or downloading the toolchain.
	log_info "Blood on Termux requires a glibc Linux userland (proot-distro ubuntu)"

	loading "Installing Blood" _blood_install_impl
}

# ===== UNINSTALL =====

_blood_uninstall_impl() {
	mkdir -p "$(dirname "$LOG_FILE")"

	_blood_remove_wrapper
	log_success "Removed host wrapper $PREFIX/bin/blood"

	if _blood_proot_installed; then
		_blood_proot_login bash -lc '
			set -e
			# Upstream installs the toolchain at /root/.blood; caches
			# live under /root/.cache/blood and /root/.local/state/blood.
			rm -rf /root/.blood /root/.cache/blood /root/.local/state/blood
		' &>>"$LOG_FILE" || {
			log_error "Failed to remove Blood from ubuntu proot (see $LOG_FILE)"
			return 1
		}
		log_success "Removed Blood toolchain from ubuntu proot"
	else
		log_info "Skipped proot cleanup (proot-distro or ubuntu not present)"
	fi

	return 0
}

uninstall_blood() {
	if ! _blood_installed_via_proot && [[ ! -e "$(_blood_wrapper_path)" ]]; then
		log_info "Blood is not installed"
		return 2
	fi

	log_info "Uninstalling Blood..."
	mkdir -p "$(dirname "$LOG_FILE")"
	_blood_uninstall_impl || return 1
	log_success "Blood uninstalled"
	return 0
}

# ===== UPDATE =====

_blood_update_do() {
	mkdir -p "$(dirname "$LOG_FILE")"

	if ! command -v proot-distro &>/dev/null || ! _blood_proot_installed; then
		log_error "Cannot update Blood: proot-distro ubuntu not provisioned"
		return 1
	fi

	_blood_ensure_ubuntu_deps_impl || {
		log_error "Failed to ensure Blood build dependencies in Ubuntu (see $LOG_FILE)"
		return 1
	}

	log_info "Running upstream Blood installer inside proot-distro"
	if ! _blood_run_upstream_install; then
		log_error "Blood update failed (see $LOG_FILE)"
		return 1
	fi

	# Belt-and-braces: if the wrapper vanished (e.g. partial install),
	# rewrite it.
	[[ -x "$(_blood_wrapper_path)" ]] || _blood_install_wrapper
	log_success "Blood updated"
}

_blood_update_impl() {
	loading "Updating Blood" _blood_update_do
}

update_blood() {
	if ! _blood_installed_via_proot; then
		log_info "Blood is not installed"
		return 2
	fi

	_check_update_needed "Blood" \
		"$(_blood_installed_version)" \
		"$(_get_blood_remote_version)" \
		_blood_update_impl
}

# ===== REINSTALL =====

reinstall_blood() {
	if _blood_installed_via_proot || [[ -e "$(_blood_wrapper_path)" ]]; then
		uninstall_blood
	fi
	install_blood
}
