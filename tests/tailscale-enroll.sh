#!/usr/bin/bash
# Runs inside a `bcvk ephemeral` VM after tests/tailscale-login.sh; `just
# tailscale-login-test` passes it in base64. With a throwaway credential, a
# stub tailscale and a per-host env file, tailscale-enroll.service must pass
# TS_UP_ARGS to `tailscale up` and the key only as a file, never in argv or
# the journal.

set -euo pipefail

work=$(mktemp -d /run/tailscale-enroll-test.XXXXXX)
secret="atomic-linux-test-$(cat /proc/sys/kernel/random/uuid)"
install -d -m 0700 /etc/credstore
install -m 0600 /dev/null /etc/credstore/tailscale.authkey
printf '%s' "${secret}" >/etc/credstore/tailscale.authkey

# The stub reports a fresh node and records what `tailscale up` received.
cat >"${work}/tailscale" <<EOF
#!/usr/bin/bash
case "\$1" in
status) echo '{"BackendState":"NeedsLogin"}' ;;
up)
    printf '%s\n' "\$@" >${work}/argv
    for arg; do
        if [[ "\${arg}" == --auth-key=file:* ]]; then
            cp "\${arg#--auth-key=file:}" ${work}/key
        fi
    done
    ;;
esac
EOF
chmod 0755 "${work}/tailscale"
# systemd execs ExecStart directly, which SELinux denies for a /run label.
if selinuxenabled; then
    chcon --reference=/usr/bin/tailscale "${work}/tailscale"
fi
mount --bind "${work}/tailscale" /usr/bin/tailscale

# /usr is read-only: overlay a writable copy of the image's share directory.
cp -a /usr/share/atomic-linux "${work}/share"
mkdir -p "${work}/share/tailscale"
echo 'TS_UP_ARGS=--advertise-tags=tag:test --accept-dns=false' >"${work}/share/tailscale/$(cat /proc/sys/kernel/hostname).env"
mount --bind "${work}/share" /usr/share/atomic-linux

systemctl daemon-reload
systemctl start tailscale-enroll.service
systemctl status --no-pager --lines=0 tailscale-enroll.service || true
# A failed condition skips the unit and still lets `systemctl start` succeed.
test "$(systemctl show -P ConditionResult tailscale-enroll.service)" = yes
test "$(systemctl show -P Result tailscale-enroll.service)" = success

grep -qx -- up "${work}/argv"
grep -qx -- --advertise-tags=tag:test "${work}/argv"
grep -qx -- --accept-dns=false "${work}/argv"
grep -qx -- '--auth-key=file:/run/credentials/tailscale-enroll.service/tailscale.authkey' "${work}/argv"
test "$(cat "${work}/key")" = "${secret}"
if grep -qF -- "${secret}" "${work}/argv" || journalctl --no-pager -b | grep -qF -- "${secret}"; then
    echo "error: the Tailscale key appeared in argv or the journal" >&2
    exit 1
fi
echo "tailscale enroll test passed"
