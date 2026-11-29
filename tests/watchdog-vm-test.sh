#!/usr/bin/bash
# The opt-in watchdog and panic reboot in a disposable libvirt VM: install
# IMAGE as composefs-vm-test does, give the VM an emulated i6300esb watchdog
# (bcvk has no option for one, so it is added with virsh and the VM cold
# started), link both drop-ins into /etc as a host owner would, then check
# that systemd armed the watchdog, that a kernel panic reboots the VM and
# that the watchdog resets a VM halted by a panic without kernel.panic.
#
# Usage: watchdog-vm-test.sh IMAGE (e.g. localhost/atomic-linux:stable)
# Environment: BCVK, BCVK_CONNECTION, PODMAN; KEEP_FAILED_VM=1 keeps a
# failed VM.

set -euo pipefail

image="${1:?usage: $0 IMAGE}"
# shellcheck source=tests/libvirt-vm.sh
source "$(dirname "$0")/libvirt-vm.sh"

readonly MARKER=/usr/share/atomic-linux-watchdog-test
readonly DROPINS=/usr/share/atomic-linux/watchdog
readonly WATCHDOG_XML="<watchdog model='i6300esb' action='reset'/>"

run_id=$(< /proc/sys/kernel/random/uuid)
VM_NAME="atomic-linux-watchdog-${run_id:0:8}"
test_image="localhost/atomic-linux-watchdog-test-${run_id:0:8}:install"
created=0
built_id=''

cleanup() {
	status=$?
	if ((status != 0 && ${KEEP_FAILED_VM:-0} == 1)); then
		printf 'Retaining failed VM %s and its image %s\n' "${VM_NAME}" "${test_image}" >&2
		exit "${status}"
	fi
	if ((created)); then
		"${BCVK}" libvirt --connect "${BCVK_CONNECTION}" rm --force "${VM_NAME}" || status=1
	fi
	if [[ -n "${built_id}" ]]; then
		"${PODMAN}" rmi --force --ignore "${built_id}" >/dev/null || status=1
	fi
	exit "${status}"
}
trap cleanup EXIT

virsh_vm() {
	virsh -c "${BCVK_CONNECTION}" "$@"
}

built_id=$(derive_image "${image}" watchdog "${MARKER}" "${test_image}")
# Set created first: a failed SSH wait can still leave a defined VM behind.
created=1
vm_install "${test_image}"
test "$(vm "cat ${MARKER}")" = watchdog

# libvirt gives every q35 domain an implicit iTCO watchdog too, and systemd
# arms only watchdog0, so keep iTCO_wdt out to make that the i6300esb. This
# holds while the initramfs carries no watchdog drivers.
vm "set -eu; mkdir -p /etc/systemd/system.conf.d
ln -s ${DROPINS}/system.conf.d/50-watchdog.conf /etc/systemd/system.conf.d/
ln -s ${DROPINS}/sysctl.d/50-panic.conf /etc/sysctl.d/
echo 'blacklist iTCO_wdt' > /etc/modprobe.d/watchdog-test.conf
sync"

# A device added with --config appears only after a cold start.
watchdog_xml=$(mktemp)
printf '%s\n' "${WATCHDOG_XML}" >"${watchdog_xml}"
virsh_vm attach-device "${VM_NAME}" "${watchdog_xml}" --config
rm -f "${watchdog_xml}"
virsh_vm destroy "${VM_NAME}"
virsh_vm start "${VM_NAME}"
wait_for_boot ''

# udev loads i6300esb only on the real root, after systemd first looks for a
# watchdog, so give systemd up to ARM_WAIT_SECS to open it.
readonly ARM_WAIT_SECS=120
wait_armed() {
	vm "for _ in \$(seq ${ARM_WAIT_SECS}); do
	grep -qx active /sys/class/watchdog/watchdog0/state 2>/dev/null && exit 0
	sleep 1
done
echo 'error: watchdog0 not armed within ${ARM_WAIT_SECS}s' >&2; exit 1"
}

wait_armed || true
# shellcheck disable=SC2016 # expanded by the VM's shell
vm 'set -eu
for wd in /sys/class/watchdog/watchdog*; do
	printf "%s: %s, %s, timeout %ss\n" "${wd}" "$(cat "${wd}/identity")" "$(cat "${wd}/state")" "$(cat "${wd}/timeout")"
done
test "$(systemctl show --property RuntimeWatchdogUSec --value)" = 30s
test "$(cat /proc/sys/kernel/panic)" = 10
grep -q i6300ESB /sys/class/watchdog/watchdog0/identity
test "$(cat /sys/class/watchdog/watchdog0/state)" = active'
echo "watchdog: armed"

# Panics the VM with kernel.panic set to $1 and waits for a new boot. The
# panic kills the SSH session, so that call's exit status means nothing.
panic_and_wait() {
	local old_boot
	wait_armed
	old_boot=$(vm 'cat /proc/sys/kernel/random/boot_id')
	VM_CALL_TIMEOUT=15 vm "sysctl -q kernel.panic=$1; echo c > /proc/sysrq-trigger" || true
	wait_for_boot "${old_boot}"
}

panic_and_wait 10
echo "panic: the kernel rebooted the VM"
# With kernel.panic=0 the kernel halts, so only the watchdog can reset it.
panic_and_wait 0
echo "hang: the watchdog reset the VM"

echo "watchdog test passed"
