#!/usr/bin/bash
# Tailscale enrolment: the auth-key unit is inert without its credential, and
# only the desktop prompts for an interactive login.
set -euo pipefail

: "${VARIANT:?VARIANT must be set}"

systemd-analyze verify --man=no tailscale-enroll.service
if systemd-analyze condition --unit=tailscale-enroll.service >/dev/null; then
	echo "error: tailscale-enroll.service would run without /etc/credstore/tailscale.authkey" >&2
	exit 1
fi
test "$(systemctl is-enabled tailscale-enroll.service)" = enabled

case "${VARIANT}" in
desktop)
	systemd-analyze verify --man=no tailscale-login.service
	systemd-analyze condition --unit=tailscale-login.service >/dev/null
	test "$(systemctl --global is-enabled tailscale-login-notify.service)" = enabled
	command -v notify-send >/dev/null
	;;
server)
	if systemctl cat tailscale-login.service >/dev/null 2>&1; then
		echo "error: the server variant ships tailscale-login.service" >&2
		exit 1
	fi
	;;
esac
