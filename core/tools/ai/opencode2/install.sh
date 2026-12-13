#!/data/data/com.termux/files/usr/bin/bash

import "@/utils/log"
import "@/utils/version"
import "@/utils/walkie"

# OpenCode2 — deprecated alias, kept for existing --opencode2 flag/scripts.
#
# History: this module used to install `@opencode-ai/cli@next` (the v2 preview
# channel, glibc binary) as `opencode2` next to the stable v1 `opencode`. Both
# halves are obsolete now: upstream stable IS v2 (@opencode/cli 2.x ships the
# `opencode` and `opencode2` bins for the same binary), and the
# `@opencode-ai/cli@next` dist-tag no longer carries a usable v2 preview.
#
# So --opencode2 now installs the exact same patched OpenCode v2 binary as
# --opencode (see ../opencode/install.sh for the musl/PT_INTERP patch set),
# exposed under the `opencode2` command name. The two commands share one
# vendor binary; uninstalling one only removes its own wrapper while the
# other is still present.

LOG_FILE="$CORE_CACHE/install_ai.log"

install_opencode2() {
	_opencode_install_variant opencode2
}

uninstall_opencode2() {
	_opencode_uninstall_variant opencode2
}

_update_opencode2() {
	_opencode_do_update opencode2
}

update_opencode2() {
	_check_update_needed "OpenCode2" "$(_get_installed_version opencode2)" "$(_get_remote_github_version anomalyco/opencode)" _update_opencode2
}

reinstall_opencode2() {
	uninstall_opencode2
	install_opencode2
}
