#!/usr/bin/bash
# Runs inside a `bcvk ephemeral` VM of the desktop variant with no Tailscale
# credential; `just tailscale-login-test` passes it in base64. The enroll unit
# must be skipped and the login unit waiting with a non-empty AuthURL, which
# needs the VM to reach Tailscale's control server.

set -euo pipefail

url=''
for _ in $(seq 1 60); do
    url=$(tailscale status --json 2>/dev/null | jq -r '.AuthURL // empty' || true)
    [[ -n "${url}" ]] && break
    sleep 2
done
# --lines=0 keeps the login URL out of the CI log.
systemctl status --no-pager --lines=0 tailscale-enroll.service tailscale-login.service || true
# Skipped means its conditions were checked and failed, not that it never ran.
test "$(systemctl show -P ConditionTimestampMonotonic tailscale-enroll.service)" -gt 0
test "$(systemctl show -P ConditionResult tailscale-enroll.service)" = no
systemctl is-active tailscale-login.service
if [[ -z "${url}" ]]; then
    echo "error: no Tailscale AuthURL within two minutes" >&2
    exit 1
fi
echo "tailscale login test passed"
