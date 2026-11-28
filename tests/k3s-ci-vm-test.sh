#!/usr/bin/bash
# "The host runs k3s, and k3s runs CI jobs", end to end in a disposable
# libvirt VM with a real disk, /var and SELinux enforcing: install IMAGE as
# composefs-vm-test does, report whether the VM can boot a KVM guest itself
# (tests/k3s-ci/nested-kvm-probe.sh; a report, never a failure), enable k3s,
# run k3s-validate and then tests/k3s-ci/checks.sh, which says what it checks.
#
# Usage: k3s-ci-vm-test.sh IMAGE (e.g. localhost/atomic-linux:stable)
# Environment: BCVK, BCVK_CONNECTION, PODMAN; POD_DNS_NAMES and
# POD_TIMEOUT_SECS for checks.sh; KEEP_FAILED_VM=1 keeps a failed VM.

set -euo pipefail

image="${1:?usage: $0 IMAGE}"
# shellcheck source=tests/libvirt-vm.sh
source "$(dirname "$0")/libvirt-vm.sh"

readonly MARKER=/usr/share/atomic-linux-k3s-ci-test

run_id=$(< /proc/sys/kernel/random/uuid)
VM_NAME="atomic-linux-k3s-ci-${run_id:0:8}"
test_image="localhost/atomic-linux-k3s-ci-test-${run_id:0:8}:install"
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

# A warning GitHub Actions also shows as an annotation.
warn() {
	if [[ -n "${GITHUB_ACTIONS:-}" ]]; then echo "::warning::$*"; fi
	echo "warning: $*" >&2
}

fixture=$(tar -C "$(dirname "$0")/k3s-ci" -czf - . | base64 -w0)

# Runs tests/k3s-ci/$1 as root in the VM with the fixture directory as its
# argument; further arguments are NAME=VALUE pairs for its environment.
run_fixture() {
	local script=$1 env=() pair
	shift
	for pair in "$@"; do
		env+=("$(printf %q "${pair}")")
	done
	vm "set -euo pipefail; dir=\$(mktemp -d /var/tmp/k3s-ci.XXXXXX); trap 'rm -rf \"\${dir}\"' EXIT
printf '%s' '${fixture}' | base64 -d | tar -xzf - -C \"\${dir}\"
env ${env[*]} bash \"\${dir}/${script}\" \"\${dir}\""
}

built_id=$(derive_image "${image}" k3s-ci "${MARKER}" "${test_image}")
# Set created first: a failed SSH wait can still leave a defined VM behind.
created=1
vm_install --disk-size 40G --memory 8G --cpus 4 "${test_image}"
test "$(vm "cat ${MARKER}")" = k3s-ci

# Bounded, so a stalled image pull or dnf install cannot fail the test.
if VM_CALL_TIMEOUT=900 run_fixture nested-kvm-probe.sh; then
	echo "nested KVM: a guest boots inside the VM"
else
	warn "nested KVM: no guest booted inside the VM, so a VM per job needs more than this depth (reported, not a failure)"
fi

vm 'set -eu; systemctl enable --now k3s.service; /usr/libexec/k3s-validate'
run_fixture checks.sh "POD_DNS_NAMES=${POD_DNS_NAMES:-fedoraproject.org}" "POD_TIMEOUT_SECS=${POD_TIMEOUT_SECS:-600}"

echo "k3s CI test passed"
