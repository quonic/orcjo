#!/usr/bin/env bash
# Prepare a host for OrcJo's podman provider: an unprivileged user with a rootless Podman socket,
# reached by OrcJo over SSH with a key that can only forward (no shell, no commands).
# Usage: deploy/podman-host.sh ROOT@HOST ORCJO_KEY.pub
# Needs podman, systemd and sshd on the host. Safe to run again (it replaces the key).
set -euo pipefail
HOST=${1:?root@host} PUB=${2:?public key file}
read -r type key _ < "$PUB"
ssh "$HOST" bash -s -- "$type" "$key" <<'REMOTE'
set -euo pipefail
command -v podman >/dev/null || { echo "podman is not installed" >&2; exit 1; }
id orcjo >/dev/null 2>&1 || useradd --create-home --comment "OrcJo rootless Podman" orcjo
grep -q '^orcjo:' /etc/subuid || { echo "no subuid range for orcjo in /etc/subuid" >&2; exit 1; }
install -d -o orcjo -g orcjo -m 0700 /home/orcjo/.ssh
# "cat" holds the connection open until OrcJo closes it; nothing else can be run with this key.
echo "restrict,port-forwarding,command=\"cat\" $1 $2 orcjo-daemon" > /home/orcjo/.ssh/authorized_keys
chown orcjo:orcjo /home/orcjo/.ssh/authorized_keys
chmod 0600 /home/orcjo/.ssh/authorized_keys
restorecon -R /home/orcjo/.ssh 2>/dev/null || true
loginctl enable-linger orcjo
uid=$(id -u orcjo)
for _ in $(seq 20); do [[ -S /run/user/$uid/bus ]] && break; sleep 0.5; done
systemctl --machine=orcjo@.host --user enable --now podman.socket
echo "socket: /run/user/$uid/podman/podman.sock"
REMOTE
