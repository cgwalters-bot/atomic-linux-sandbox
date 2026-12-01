#!/usr/bin/bash
# Lifecycle check for a composefs-native build (`just build`) in a
# disposable libvirt VM: install, then stage, switch and roll back across
# three derived images, with an /etc and /var edit that must survive. The
# first three boots also check the image-owned k3s manifest lifecycle.
# On the first installed boot it checks a unit gated on the install-time
# hostname, then records which bootloader started the system, the Secure
# Boot state and the ESP's headroom (libvirt-vm.sh, check_boot), and
# reports, without failing, whether btrfs fs-verity reads of compressed
# extents work (btrfs-verity-check.sh).
#
# Usage: composefs-vm-test.sh IMAGE (e.g. localhost/atomic-linux:composefs)
# Environment: BCVK, BCVK_CONNECTION, PODMAN, EXPECT_BOOTLOADER (grub);
# KEEP_FAILED_VM=1 keeps a failed VM for debugging.
# COMPOSEFS_TEST_UPDATE_SERVICE=0 uses a manual upgrade on images that
# intentionally mask the bootc update timer and service.

set -euo pipefail

image="${1:?usage: $0 IMAGE}"
# shellcheck source=tests/libvirt-vm.sh
source "$(dirname "$0")/libvirt-vm.sh"

readonly MARKER=/usr/share/atomic-linux-composefs-test
readonly MANIFEST=atomic-linux-image-test.json
readonly MANIFEST_LINK=/var/lib/rancher/k3s/server/manifests/atomic-linux-image/${MANIFEST}
readonly FIRST_BOOT_HOST=first-boot-test
readonly VERITY_CHECK_SECS=300
readonly TEST_UPDATE_SERVICE="${COMPOSEFS_TEST_UPDATE_SERVICE:-1}"

run_id=$(< /proc/sys/kernel/random/uuid)
VM_NAME="atomic-linux-composefs-${run_id:0:8}"
# bootc upgrade re-pulls the booted reference, so "current" is retagged to
# the next build; "other" is the bootc switch target.
test_repo="localhost/atomic-linux-composefs-test-${run_id:0:8}"
created=0
built_ids=()

cleanup() {
	status=$?
	if ((status != 0 && ${KEEP_FAILED_VM:-0} == 1)); then
		printf 'Retaining failed VM %s and its images %s:*\n' "${VM_NAME}" "${test_repo}" >&2
		exit "${status}"
	fi
	if ((created)); then
		"${BCVK}" libvirt --connect "${BCVK_CONNECTION}" rm --force "${VM_NAME}" || status=1
	fi
	# By ID: retagging "current" leaves earlier builds untagged.
	if ((${#built_ids[@]})); then
		"${PODMAN}" rmi --force --ignore "${built_ids[@]}" >/dev/null || status=1
	fi
	exit "${status}"
}
trap cleanup EXIT

# Build sibling images with a marker and, in the first two, a ConfigMap.
derive() {
	local revision=$1 tag=$2 dir id configmap
	dir=$(mktemp -d)
	printf 'FROM %s\nRUN echo %s > %s\n' "${image}" "${revision}" "${MARKER}" >"${dir}/Containerfile"
	if [[ "${revision}" != three ]]; then
		configmap=$(printf '{"apiVersion":"v1","kind":"ConfigMap","metadata":{"name":"atomic-linux-image-test","namespace":"default"},"data":{"revision":"%s"}}' "${revision}")
		printf '%s\n' "RUN image=\$(jq -er '.\"image-name\"' /usr/share/ublue-os/image-info.json) && \\" \
			"    dir=\"/usr/share/\${image}/k3s\" && mkdir -p \"\${dir}\" && \\" \
			"    echo '${configmap}' > \"\${dir}/${MANIFEST}\"" >>"${dir}/Containerfile"
	fi
	# Only the installed image needs the first-boot probe.
	if [[ "${revision}" == one ]]; then
		cp "$(dirname "$0")/first-boot-hostname/"{first-boot-hostname.service,"${FIRST_BOOT_HOST}.env"} "${dir}/" || { rm -rf "${dir}"; return 1; }
		printf '%s\n' 'COPY first-boot-hostname.service /usr/lib/systemd/system/' \
			"COPY ${FIRST_BOOT_HOST}.env /usr/share/atomic-linux-test/" \
			'RUN systemctl enable first-boot-hostname.service' >>"${dir}/Containerfile"
	fi
	id=$("${PODMAN}" build --quiet --tag "${test_repo}:${tag}" "${dir}") || { rm -rf "${dir}"; return 1; }
	rm -rf "${dir}"
	built_ids+=("${id}")
}

expect_marker() {
	local want=$1 got
	got=$(vm "cat ${MARKER}")
	if [[ "${got}" != "${want}" ]]; then
		echo "error: booted marker is '${got}', expected '${want}'" >&2
		return 1
	fi
	echo "booted ${want}"
}

expect_manifest() {
	local revision=$1
	VM_CALL_TIMEOUT=180 vm 'systemctl start k3s.service'
	if [[ "${revision}" == absent ]]; then
		VM_CALL_TIMEOUT=15 vm "test ! -L '${MANIFEST_LINK}' && test ! -e '${MANIFEST_LINK}'"
	else
		VM_CALL_TIMEOUT=100 vm "k3s kubectl -n default wait configmap/atomic-linux-image-test \
			--for=create --for=jsonpath='{.data.revision}'='${revision}' --timeout=90s && \
			test -L '${MANIFEST_LINK}' && test -f '${MANIFEST_LINK}'"
	fi
}

stage_with_update_service() {
	local digest=$1 boot_id booted_verity
	boot_id=$(vm 'cat /proc/sys/kernel/random/boot_id')
	booted_verity=$(vm 'bootc status --format=json | jq -er .status.booted.composefs.verity')

	# bcvk writes the host storage setting through tmpfiles, after systemd has
	# read system.conf.d. Reload so the real oneshot can see the retagged image.
	VM_CALL_TIMEOUT="${BOOT_WAIT_SECS}" vm 'set -euo pipefail
systemctl daemon-reload
systemctl show-environment | grep -Fx STORAGE_OPTS=additionalimagestore=/run/host-container-storage
systemctl start bootc-fetch-apply-updates.service'

	# A condition skip can return success, so check the staged manifest too.
	if ! vm "bootc status --format=json | jq -e --arg ref '${test_repo}:current' --arg digest '${digest}' --arg verity '${booted_verity}' '
    .status.booted.composefs.verity == \$verity and
    .status.booted.image.imageDigest != \$digest and
    .status.staged.image.image.image == \$ref and
    .status.staged.image.imageDigest == \$digest
    ' >/dev/null"; then
		echo "error: expected ${test_repo}:current (${digest}) staged with deployment ${booted_verity} still booted" >&2
		vm 'bootc status' >&2 || true
		return 1
	fi
	test "$(vm 'cat /proc/sys/kernel/random/boot_id')" = "${boot_id}"
	expect_marker one
}

derive one current
derive three other

# Set created first: a failed SSH wait can still leave a defined VM behind.
created=1
vm_install --disk-size 20G --memory 4G --cpus 4 --karg="systemd.hostname=${FIRST_BOOT_HOST}" "${test_repo}:current"

# The unit is ordered before sshd, so no start or retry is needed after SSH.
VM_CALL_TIMEOUT=30 vm 'systemctl status --no-pager first-boot-hostname.service'

# shellcheck disable=SC2016 # expanded by the VM's shell
vm 'set -eu
bootc status --format=json | jq -e ".status.booted.composefs != null and .status.booted.ostree == null" >/dev/null
test "$(findmnt -no SOURCE /)" = "composefs:$(bootc status --format=json | jq -r .status.booted.composefs.verity)"
test "$(getenforce)" = Enforcing
systemctl start k3s-preflight.service
systemctl is-active k3s-preflight.service
echo local-etc > /etc/atomic-linux-composefs-test
echo local-var > /var/atomic-linux-composefs-test'
expect_marker one
expect_manifest one
check_boot
# Report only until a kernel with the fix exists to pin (issue #94).
verity_check=$(base64 -w0 "$(dirname "$0")/btrfs-verity-check.sh")
# The guest's own timeout stops it there too, before the gating steps go on.
if ! VM_CALL_TIMEOUT=$((VERITY_CHECK_SECS + 30)) vm "echo ${verity_check} | base64 -d >/run/btrfs-verity-check.sh && timeout ${VERITY_CHECK_SECS} bash /run/btrfs-verity-check.sh"; then
	echo "${GITHUB_ACTIONS:+::warning::}btrfs fs-verity check failed or found the read bug; see its output above" >&2
fi

if [[ "${TEST_UPDATE_SERVICE}" != 0 ]]; then
	# Keep the production schedule from racing the explicit start below.
	vm 'set -eu
test ! -e /run/ostree-booted
systemctl is-active bootc-fetch-apply-updates.timer
systemctl stop bootc-fetch-apply-updates.timer'
fi
derive two current
if [[ "${TEST_UPDATE_SERVICE}" != 0 ]]; then
	staged_digest=$("${PODMAN}" image inspect --format '{{.Digest}}' "${test_repo}:current")
	stage_with_update_service "${staged_digest}"
else
	vm 'bootc upgrade'
fi

reboot_and_wait
expect_marker two
expect_manifest two
if [[ "${TEST_UPDATE_SERVICE}" != 0 ]]; then
	vm "bootc status --format=json | jq -e --arg digest '${staged_digest}' '.status.booted.image.imageDigest == \$digest' >/dev/null"
fi
# shellcheck disable=SC2016 # expanded by the VM's shell
vm 'set -eu
test "$(cat /etc/atomic-linux-composefs-test)" = local-etc
test "$(cat /var/atomic-linux-composefs-test)" = local-var
test "$(getenforce)" = Enforcing'

vm "bootc switch --transport containers-storage ${test_repo}:other"
reboot_and_wait
expect_marker three
expect_manifest absent

vm 'bootc rollback'
reboot_and_wait
expect_marker two
vm "bootc status --format=json | jq -e '.status.rollback.image.image.image == \"${test_repo}:other\"' >/dev/null"

echo "composefs lifecycle test passed"
