#!/usr/bin/bash
# "k3s runs CI jobs", run as root in a disposable test VM once k3s is up and
# k3s-validate has passed (tests/k3s-ci-vm-test.sh). It checks that:
# - SELinux is still enforcing and the node is Ready;
# - k3s-preflight with K3S_PREFLIGHT_REQUIRE_KVM=1 passes exactly when the
#   VM has a usable /dev/kvm and VMX/SVM;
# - pods resolve each of POD_DNS_NAMES that the host resolves: k3s points
#   CoreDNS at /run/systemd/resolve/resolv.conf, which lacks systemd-resolved's
#   per-link servers, so a name only one link resolves can be missing in pods
#   (the test VM has one link, so there this only checks plain resolution);
# - a hostUsers: false pod gets a non-identity uid_map, and rootless podman
#   runs in such a pod;
# - a disposable Forgejo in k3s dispatches a workflow to forgejo-runner in
#   one-job mode in a pod, and the run succeeds.
#
# Usage: checks.sh FIXTURE_DIR (holding pods.yaml and runner.yaml)
# Environment: POD_DNS_NAMES (space-separated, default fedoraproject.org),
# POD_TIMEOUT_SECS (600, each pod's budget including its image pull).

set -euo pipefail

dir="${1:?usage: $0 FIXTURE_DIR}"
readonly NS=k3s-ci
readonly BUSYBOX=docker.io/library/busybox@sha256:9db7b59979c38555a39def84a31fb98b5296952f9e3afd4f6f11f05b07adfab0
readonly POD_TIMEOUT_SECS="${POD_TIMEOUT_SECS:-600}"
# `admin` is a name Forgejo reserves.
readonly FORGEJO_ADMIN=ci-admin
readonly FORGEJO_REPO="${FORGEJO_ADMIN}/ci"
readonly FORGEJO_URL="http://forgejo.${NS}.svc.cluster.local:3000/"
readonly WORKFLOW=hello.yml
read -ra dns_names <<<"${POD_DNS_NAMES:-fedoraproject.org}"

work=$(mktemp -d)
trap 'rm -rf "${work}"' EXIT

kubectl() {
	k3s kubectl -n "${NS}" "$@"
}

# Waits for pod $1 to exit; fails, with its log, unless it succeeded.
wait_pod() {
	local pod=$1 phase deadline=$((SECONDS + POD_TIMEOUT_SECS))
	while true; do
		phase=$(kubectl get pod "${pod}" -o jsonpath='{.status.phase}')
		case "${phase}" in
		Succeeded) return 0 ;;
		Failed)
			kubectl logs "${pod}" >&2 || true
			echo "error: pod ${pod} failed" >&2
			return 1
			;;
		esac
		if ((SECONDS >= deadline)); then
			kubectl describe pod "${pod}" >&2 || true
			echo "error: pod ${pod} did not finish within ${POD_TIMEOUT_SECS}s" >&2
			return 1
		fi
		sleep 2
	done
}

test "$(getenforce)" = Enforcing
k3s kubectl wait --for=condition=Ready node --all --timeout=60s >/dev/null

if test -r /dev/kvm && test -w /dev/kvm && grep -Eq '(^|[[:space:]])(vmx|svm)([[:space:]]|$)' /proc/cpuinfo; then
	kvm=available
else
	kvm=unavailable
fi
if preflight_err=$(K3S_PREFLIGHT_REQUIRE_KVM=1 /usr/libexec/k3s-preflight 2>&1); then
	preflight=available
else
	preflight=unavailable
fi
if [[ "${preflight}" != "${kvm}" ]]; then
	printf '%s\n' "${preflight_err}" >&2
	echo "error: KVM is ${kvm}, but k3s-preflight with K3S_PREFLIGHT_REQUIRE_KVM=1 says ${preflight}" >&2
	exit 1
fi
echo "KVM preflight: KVM is ${kvm}, and k3s-preflight agrees"

# The namespace and its default service account first, which pod admission
# waits for only briefly; then all pods at once, so the image pulls overlap.
k3s kubectl create namespace "${NS}" >/dev/null
for attempt in $(seq 1 30); do
	kubectl get serviceaccount default >/dev/null 2>&1 && break
	test "${attempt}" -lt 30 || exit 1
	sleep 1
done
k3s kubectl apply -f "${dir}/pods.yaml" >/dev/null

# shellcheck disable=SC2016 # expanded by the pod's shell
kubectl run dns --restart=Never --image="${BUSYBOX}" -- \
	sh -c 'for name; do if nslookup "${name}" >/dev/null 2>&1; then echo "ok ${name}"; else echo "missing ${name}"; fi; done' sh "${dns_names[@]}" >/dev/null
wait_pod dns
pod_dns=$(kubectl logs dns)
for name in "${dns_names[@]}"; do
	if ! getent ahosts "${name}" >/dev/null; then
		echo "error: the host does not resolve ${name}; POD_DNS_NAMES must be names it does" >&2
		exit 1
	fi
	if ! grep -Fqx "ok ${name}" <<<"${pod_dns}"; then
		echo "error: the host resolves ${name} but pods do not; CoreDNS lacks the host's per-link resolvers" >&2
		exit 1
	fi
done
echo "pod DNS: pods resolve ${dns_names[*]} as the host does"

wait_pod userns
uid_map=$(kubectl logs userns)
read -r inside outside count <<<"${uid_map}"
printf 'userns pod uid_map: %s %s %s\n' "${inside}" "${outside}" "${count}"
if [[ "${inside}" != 0 || ! "${outside}" =~ ^[1-9][0-9]*$ ]]; then
	echo "error: the hostUsers: false pod's root is not mapped to a non-root host user" >&2
	exit 1
fi

wait_pod podman
podman_log=$(kubectl logs podman)
printf '%s\n' "${podman_log}"
if ! grep -q '^label: .*:container_engine_t:' <<<"${podman_log}"; then
	echo "error: the podman pod is not confined as container_engine_t" >&2
	exit 1
fi
# Rootless: the nested container's root is the pod's user 1000.
if ! grep -Eq '^[[:space:]]*0[[:space:]]+1000[[:space:]]+1$' <<<"${podman_log}"; then
	echo "error: the nested container's root is not the pod's user 1000" >&2
	exit 1
fi
echo "rootless podman ran in a hostUsers: false pod"

if ! kubectl wait --for=condition=Ready pod/forgejo --timeout="${POD_TIMEOUT_SECS}s" >/dev/null; then
	kubectl describe pod forgejo >&2 || true
	kubectl logs forgejo >&2 || true
	echo "error: Forgejo did not become ready within ${POD_TIMEOUT_SECS}s" >&2
	exit 1
fi
# The CLI prints the generated password; nobody needs it.
kubectl exec forgejo -- forgejo admin user create --username "${FORGEJO_ADMIN}" \
	--email "${FORGEJO_ADMIN}@example.org" --random-password --must-change-password=false --admin >/dev/null
token=$(kubectl exec forgejo -- forgejo admin user generate-access-token --username "${FORGEJO_ADMIN}" \
	--token-name k3s-ci --scopes all --raw)
# In a file, so the token is in no command line.
(
	umask 077
	printf 'Authorization: token %s\n' "${token}" >"${work}/auth"
)
pod_ip=$(kubectl get pod forgejo -o jsonpath='{.status.podIP}')

# The API from the VM to the pod's IP: METHOD PATH [JSON]. Prints the
# answer, or Forgejo's error on stderr.
api() {
	local answer
	if ! answer=$(curl --fail-with-body --silent --show-error --max-time 30 --header @"${work}/auth" \
		--header 'Content-Type: application/json' --request "$1" "http://${pod_ip}:3000/api/v1$2" ${3:+--data "$3"}); then
		printf 'error: %s %s: %s\n' "$1" "$2" "${answer}" >&2
		return 1
	fi
	printf '%s\n' "${answer}"
}

api POST /user/repos '{"name": "ci", "auto_init": true, "default_branch": "main"}' >/dev/null
# shellcheck disable=SC2016 # expanded by the job's shell
workflow=$(printf '%s\n' 'on:' '  workflow_dispatch:' 'jobs:' '  hello:' '    runs-on: k3s' '    steps:' \
	'      - shell: sh' '        run: echo "hello from $(uname -n)"' | base64 -w0)
api POST "/repos/${FORGEJO_REPO}/contents/.forgejo/workflows/${WORKFLOW}" \
	"{\"content\": \"${workflow}\", \"branch\": \"main\"}" >/dev/null
registration=$(api POST "/repos/${FORGEJO_REPO}/actions/runners" '{"name": "k3s"}')
(
	umask 077
	jq -r --arg url "${FORGEJO_URL}" '"runner:\n  capacity: 1\n  fetch_interval: 1s\n  labels: [\"k3s:host\"]\ncache:\n  enabled: false\nserver:\n  connections:\n    ci:\n      url: \($url)\n      uuid: \(.uuid)\n      token: \(.token)"' \
		<<<"${registration}" >"${work}/runner.yml"
)
kubectl create secret generic runner-config --from-file=runner.yml="${work}/runner.yml" >/dev/null
run_id=$(api POST "/repos/${FORGEJO_REPO}/actions/workflows/${WORKFLOW}/dispatches" \
	'{"ref": "main", "return_run_info": true}' | jq -er .id)
k3s kubectl apply -f "${dir}/runner.yaml" >/dev/null
wait_pod runner
kubectl logs runner

# The runner reports the result as it exits; allow the server a moment.
for _ in $(seq 1 30); do
	status=$(api GET "/repos/${FORGEJO_REPO}/actions/runs/${run_id}" | jq -r .status)
	case "${status}" in
	success) break ;;
	failure | cancelled | skipped)
		echo "error: workflow run ${run_id} ended ${status}" >&2
		exit 1
		;;
	esac
	sleep 2
done
if [[ "${status}" != success ]]; then
	echo "error: workflow run ${run_id} is still ${status}" >&2
	exit 1
fi
echo "forgejo-runner one-job in a k3s pod ran a dispatched workflow"

test "$(getenforce)" = Enforcing
echo "k3s CI checks passed"
