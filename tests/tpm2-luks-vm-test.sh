#!/usr/bin/bash
# An unattended encrypted install in a disposable libvirt VM with bcvk's
# swtpm TPM 2.0. A first install of IMAGE gives the VM a system to run the
# installer from; it then runs `bootc install to-disk --block-setup
# tpm2-luks` onto a second disk, which replaces the first. That system must
# unlock root with the TPM and reach multi-user.target with no console input
# (headless=true would fail rather than prompt). The test then runs the
# commands of "Encrypted root with TPM2 unlock" in docs/install.md: it
# enrolls a recovery key, checks that it opens the volume, rebinds the TPM
# key to PCR 7, and the second boot must again reach multi-user.target
# unattended.
#
# Usage: tpm2-luks-vm-test.sh IMAGE (e.g. localhost/atomic-linux:stable)
# Environment: BCVK, BCVK_CONNECTION, BCVK_FIRMWARE, PODMAN; KEEP_FAILED_VM=1
# keeps a failed VM for debugging. Needs qemu-img and virsh.

set -euo pipefail

image="${1:?usage: $0 IMAGE}"
# shellcheck source=tests/libvirt-vm.sh
source "$(dirname "$0")/libvirt-vm.sh"

readonly MARKER=/usr/share/atomic-linux-tpm2-luks-test
readonly HOST_STORAGE=/run/host-container-storage
# The second disk's libvirt target and serial; the serial names it
# /dev/disk/by-id/virtio-target in the VM.
readonly TARGET_DEV=vdb
readonly TARGET_SERIAL=target
# The policy docs/install.md rebinds the TPM key to.
readonly PCRS=7

run_id=$(< /proc/sys/kernel/random/uuid)
VM_NAME="atomic-linux-tpm2-luks-${run_id:0:8}"
test_repo="localhost/atomic-linux-tpm2-luks-test-${run_id:0:8}"
work=$(mktemp -d)
created=0
built_ids=()

cleanup() {
	status=$?
	if ((status != 0 && ${KEEP_FAILED_VM:-0} == 1)); then
		printf 'Retaining failed VM %s, its image %s and %s\n' "${VM_NAME}" "${test_repo}" "${work}" >&2
		exit "${status}"
	fi
	if ((created)); then
		"${BCVK}" libvirt --connect "${BCVK_CONNECTION}" rm --force "${VM_NAME}" || status=1
	fi
	if ((${#built_ids[@]})); then
		"${PODMAN}" rmi --force --ignore "${built_ids[@]}" >/dev/null || status=1
	fi
	rm -rf "${work}"
	exit "${status}"
}
trap cleanup EXIT

# Prints the end of the VM's serial console, for a boot that did not come back.
print_console() {
	echo "Last 200 lines of the serial console:" >&2
	tail -n 200 "${work}/serial.log" | tr -d '\r' | sed -E 's/\x1b\[[0-9;?]*[A-Za-z]//g' >&2 || true
}

# Runs as root in the VM. Fails unless the booted system is the composefs
# install with root on a LUKS2 volume whose TPM2 token is sealed to the
# PCRs in $1 (empty: none) and that has $2 recovery keys, and luks.options
# keeps headless=true.
check_encrypted_boot() {
	local pcrs=$1 recovery=$2 dev uuid tokens
	systemctl is-system-running --wait >/dev/null || true
	systemctl is-active multi-user.target
	bootc status --format=json | jq -e '.status.booted.composefs != null' >/dev/null
	uuid=$(sed -n 's/.*[[:space:]]luks\.uuid=\([^[:space:]]*\).*/\1/p' /proc/cmdline)
	if [[ -z "${uuid}" ]]; then
		echo "error: no luks.uuid= on the kernel command line: $(cat /proc/cmdline)" >&2
		return 1
	fi
	if ! grep -Eq '(^|[[:space:]])luks\.options=([^[:space:]]*,)?headless=true' /proc/cmdline; then
		echo "error: luks.options lacks headless=true, so a failed unlock would wait for input: $(cat /proc/cmdline)" >&2
		return 1
	fi
	dev="/dev/disk/by-uuid/${uuid#luks-}"
	# The composefs root's objects live on the physical root, mounted from
	# the opened volume.
	if [[ -z "$(lsblk -nro TYPE,MOUNTPOINTS "${dev}" | awk '$1 == "crypt" && NF > 1')" ]]; then
		echo "error: ${dev} is not open and mounted:" >&2
		lsblk -o NAME,TYPE,MOUNTPOINTS >&2
		return 1
	fi
	tokens=$(cryptsetup luksDump --dump-json-metadata "${dev}" |
		jq -c '[[.tokens[] | select(.type == "systemd-tpm2") | .["tpm2-pcrs"]],
			([.tokens[] | select(.type == "systemd-recovery")] | length)]')
	printf 'TPM2 tokens on %s by PCRs, and recovery keys: %s\n' "${dev}" "${tokens}"
	if [[ "${tokens}" != "[[[${pcrs}]],${recovery}]" ]]; then
		echo "error: expected one TPM2 token sealed to PCRs [${pcrs}] and ${recovery} recovery keys" >&2
		return 1
	fi
}

# Runs as root in the VM: the commands from docs/install.md. The recovery
# key stays in the VM; it is only checked to open the volume.
enroll_recovery_and_pcrs() {
	local pcrs=$1 dev key
	dev=/dev/disk/by-uuid/$(sed -n 's/.*luks\.uuid=\([^ ]*\).*/\1/p' /proc/cmdline)
	key=$(systemd-cryptenroll --unlock-tpm2-device=auto --recovery-key "${dev}")
	if ! cryptsetup open --test-passphrase --key-file=<(printf %s "${key}") "${dev}"; then
		echo "error: the recovery key does not open ${dev}" >&2
		return 1
	fi
	systemd-cryptenroll --unlock-tpm2-device=auto --wipe-slot=tpm2 \
		--tpm2-device=auto --tpm2-pcrs="${pcrs}" "${dev}"
}

in_vm() {
	local fn=$1
	shift
	vm "set -euo pipefail; $(declare -f "${fn}"); ${fn} $(printf '%q ' "$@")"
}

id=$(derive_image "${image}" tpm2-luks "${MARKER}" "${test_repo}")
built_ids+=("${id}")

# bcvk sets up the domain (UEFI, a swtpm TPM 2.0, SSH through SMBIOS
# credentials on every boot, the host's storage at HOST_STORAGE) by
# installing the image unencrypted.
created=1
"${BCVK}" libvirt --connect "${BCVK_CONNECTION}" run --name "${VM_NAME}" --bind-storage-ro \
	${BCVK_FIRMWARE:+--firmware "${BCVK_FIRMWARE}"} --filesystem btrfs --disk-size 20G --memory 4G --cpus 4 \
	--platform-console-log "${work}/serial.log" --detach --ssh-wait "${test_repo}"
"${BCVK}" libvirt --connect "${BCVK_CONNECTION}" stop --force "${VM_NAME}"
qemu-img create -q -f qcow2 "${work}/target.qcow2" 20G
virsh -c "${BCVK_CONNECTION}" attach-disk "${VM_NAME}" "${work}/target.qcow2" "${TARGET_DEV}" \
	--config --targetbus virtio --subdriver qcow2 --serial "${TARGET_SERIAL}"
"${BCVK}" libvirt --connect "${BCVK_CONNECTION}" start "${VM_NAME}"
wait_for_boot '' || { print_console; exit 1; }

# The installer runs on the VM, so bootc seals the key with the VM's TPM.
# --generic-image leaves the VM's firmware boot entries alone; the disk is
# found by the removable-media path once it replaces the first. console=
# sends the installed kernel's output to the serial log.
vm "set -eu
export STORAGE_OPTS=additionalimagestore=${HOST_STORAGE}
podman run --rm --privileged --pid=host --net=none --env=STORAGE_OPTS \
	-v ${HOST_STORAGE}:${HOST_STORAGE} -v /var/lib/containers:/var/lib/containers \
	-v /var/tmp:/var/tmp -v /dev:/dev --security-opt label=type:unconfined_t \
	${test_repo} \
	bootc install to-disk --block-setup tpm2-luks --generic-image --skip-fetch-check --wipe \
	--karg console=ttyS0,115200n8 /dev/disk/by-id/virtio-${TARGET_SERIAL}"

"${BCVK}" libvirt --connect "${BCVK_CONNECTION}" stop --force "${VM_NAME}"
virsh -c "${BCVK_CONNECTION}" detach-disk "${VM_NAME}" "${TARGET_DEV}" --config
disk=$(virsh -c "${BCVK_CONNECTION}" domblklist "${VM_NAME}" --details | awk '$2 == "disk" { print $4; exit }')
if [[ "${disk}" != *.qcow2 ]]; then
	echo "error: unexpected disk '${disk}' in ${VM_NAME}" >&2
	exit 1
fi
cp "${work}/target.qcow2" "${disk}"
rm "${work}/target.qcow2"
"${BCVK}" libvirt --connect "${BCVK_CONNECTION}" start "${VM_NAME}"
if ! wait_for_boot ''; then
	print_console
	echo "error: the tpm2-luks install did not unlock root and boot unattended" >&2
	exit 1
fi
in_vm check_encrypted_boot '' 0
booted=$(vm "cat ${MARKER}")
if [[ "${booted}" != tpm2-luks ]]; then
	echo "error: booted marker is '${booted}', expected 'tpm2-luks'" >&2
	exit 1
fi

in_vm enroll_recovery_and_pcrs "${PCRS}"
if ! reboot_and_wait; then
	print_console
	echo "error: the second boot, with the key sealed to PCR ${PCRS}, did not unlock root unattended" >&2
	exit 1
fi
in_vm check_encrypted_boot "${PCRS}" 1

echo "tpm2-luks test passed"
