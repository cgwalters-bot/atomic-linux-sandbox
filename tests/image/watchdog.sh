#!/usr/bin/bash
# The watchdog and panic-reboot drop-ins ship, and stay inactive by default.
set -euo pipefail

readonly dir=/usr/share/atomic-linux/watchdog

grep -qx 'RuntimeWatchdogSec=30s' "${dir}/system.conf.d/50-watchdog.conf"
grep -qx 'kernel.panic = 10' "${dir}/sysctl.d/50-panic.conf"

# grep exits 2 for a missing directory even when another path matches, so
# judge by its output.
active=$(grep -rsE '^\s*RuntimeWatchdogSec=' /etc/systemd/system.conf /etc/systemd/system.conf.d \
	/usr/lib/systemd/system.conf.d /usr/local/lib/systemd/system.conf.d || true)
if [[ -n "${active}" ]]; then
	echo "error: a runtime watchdog is enabled by default:" >&2
	echo "${active}" >&2
	exit 1
fi

active=$(grep -rsE '^\s*kernel\.panic\s*=' /etc/sysctl.conf /etc/sysctl.d /usr/lib/sysctl.d /usr/local/lib/sysctl.d || true)
if [[ -n "${active}" ]]; then
	echo "error: kernel.panic is set by default:" >&2
	echo "${active}" >&2
	exit 1
fi
