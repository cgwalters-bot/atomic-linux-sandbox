#!/usr/bin/bash
# Whether this VM can run KVM guests itself, the depth a VM per CI job
# (KubeVirt, or bcvk in a pod) would need. Run as root in the test VM; it
# boots the VM's own kernel, without a root filesystem, under qemu with
# -accel kvm, and passes once that kernel prints its banner. It exits
# non-zero with the reason otherwise; tests/k3s-ci-vm-test.sh only reports it.

set -euo pipefail

# Fedora, with dnf for qemu; the image pods.yaml pins.
readonly IMAGE=quay.io/podman/stable@sha256:f7a17ef911a2b9b866ada8a9426a07e29a6e4f8109ef8c0e0b7010c2541b4e49
readonly GUEST_TIMEOUT_SECS=120

if [[ ! -c /dev/kvm ]]; then
	echo "no /dev/kvm in the VM" >&2
	exit 1
fi
if ! grep -Eq '(^|[[:space:]])(vmx|svm)([[:space:]]|$)' /proc/cpuinfo; then
	echo "the VM's CPU has no VMX or SVM flag" >&2
	exit 1
fi
kernel="/usr/lib/modules/$(uname -r)/vmlinuz"
# panic=-1 and -no-reboot end qemu when the kernel finds no root.
out=$(podman run --rm --device /dev/kvm --security-opt label=disable -v "${kernel}:/vmlinuz:ro" "${IMAGE}" \
	sh -c "dnf -q -y install qemu-system-x86-core >/dev/null && timeout ${GUEST_TIMEOUT_SECS} qemu-system-x86_64 \
		-accel kvm -cpu host -m 512 -nodefaults -display none -serial stdio -no-reboot \
		-kernel /vmlinuz -append 'console=ttyS0 panic=-1'" 2>&1) || true
if ! grep -q 'Linux version' <<<"${out}"; then
	tail -n 20 <<<"${out}" >&2
	echo "no KVM guest booted" >&2
	exit 1
fi
echo "a KVM guest kernel booted inside the VM"
