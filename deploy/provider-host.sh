#!/usr/bin/env bash
# Prepare a host for OrcJo's podman and libvirt providers: an unprivileged user "orcjo" that runs
# the containers and VMs, reached over SSH with a key that can only forward (no shell).
# Usage: deploy/provider-host.sh ROOT@HOST ORCJO_KEY.pub podman|libvirt...
# Needs systemd and sshd on the host, and Podman, or libvirt with QEMU/KVM and passt.
# Prints the socket for each provider's `url`. Safe to run again (it replaces the key).
set -euo pipefail
HOST=${1:?root@host} PUB=${2:?public key file}; shift 2
[[ $# -gt 0 ]] || { echo "name at least one of: podman libvirt" >&2; exit 1; }
for w in "$@"; do [[ $w == podman || $w == libvirt ]] || { echo "unknown: $w" >&2; exit 1; }; done
read -r type key _ < "$PUB"
ssh "$HOST" bash -s -- "$type" "$key" "$@" <<'REMOTE'
set -euo pipefail
type=$1 key=$2; shift 2
need() { command -v "$1" >/dev/null || { echo "$1 is not installed" >&2; exit 1; }; }
for w in "$@"; do
	case $w in
	podman) need podman ;;
	libvirt)
		need virsh; need qemu-img; need passt
		# Either the modular daemons, which virtproxyd puts behind one socket, or the single libvirtd.
		if command -v virtproxyd >/dev/null && command -v virtqemud >/dev/null && command -v virtstoraged >/dev/null; then
			daemons="virtqemud virtstoraged virtproxyd"
		else
			need libvirtd; daemons=libvirtd
		fi ;;
	esac
done
id orcjo >/dev/null 2>&1 || useradd --create-home --comment "OrcJo containers and VMs" orcjo
install -d -o orcjo -g orcjo -m 0700 /home/orcjo/.ssh
# "cat" holds the connection open until OrcJo closes it; nothing else can be run with this key.
echo "restrict,port-forwarding,command=\"cat\" $type $key orcjo-daemon" > /home/orcjo/.ssh/authorized_keys
chown orcjo:orcjo /home/orcjo/.ssh/authorized_keys
chmod 0600 /home/orcjo/.ssh/authorized_keys
restorecon -R /home/orcjo/.ssh 2>/dev/null || true
loginctl enable-linger orcjo
uid=$(id -u orcjo) run=/run/user/$(id -u orcjo)
for _ in $(seq 20); do [[ -S $run/bus ]] && break; sleep 0.5; done
user() { systemctl --machine=orcjo@.host --user "$@"; }
for w in "$@"; do
	case $w in
	podman)
		grep -q '^orcjo:' /etc/subuid || { echo "no subuid range for orcjo in /etc/subuid" >&2; exit 1; }
		# By default the API service ends after 5 idle seconds, and a request that comes in just then
		# gets no answer. OrcJo polls about that often, so let the service stay.
		conf=/home/orcjo/.config/containers/containers.conf.d
		install -d -o orcjo -g orcjo /home/orcjo/.config /home/orcjo/.config/containers $conf
		printf '[engine]\nservice_timeout = 0\n' > $conf/orcjo.conf
		user enable --now podman.socket
		user try-restart podman.service
		echo "podman socket: $run/podman/podman.sock" ;;
	libvirt)
		# libvirt only starts a user's daemons on demand, for local clients. Keep them running.
		# KillMode: VMs outlive a restart of the daemon, which finds them again.
		units=/home/orcjo/.config/systemd/user
		install -d -o orcjo -g orcjo /home/orcjo/.config /home/orcjo/.config/systemd $units
		# By default passt lets a VM reach what listens on the host's loopback, at the gateway's
		# address. libvirt has no setting for that, so it finds this wrapper instead. DNS goes to
		# the host's resolver, which is often on the loopback too, at an address of its own.
		install -d -o orcjo -g orcjo /home/orcjo/libexec
		cat > /home/orcjo/libexec/passt <<-'WRAPPER'
			#!/bin/sh
			exec /usr/bin/passt --no-map-gw --dns-forward 169.254.1.1 "$@"
		WRAPPER
		chmod 0755 /home/orcjo/libexec/passt
		cat > $units/orcjo-libvirt@.service <<'UNIT'
[Unit]
Description=libvirt for OrcJo's job VMs (%i)

[Service]
Environment=PATH=%h/libexec:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ExecStart=/usr/bin/env %i
KillMode=process
Restart=always
RestartSec=2s

[Install]
WantedBy=default.target
UNIT
		user daemon-reload
		for d in $daemons; do user enable orcjo-libvirt@$d.service; user restart orcjo-libvirt@$d.service; done
		sock=$run/libvirt/libvirt-sock
		for _ in $(seq 20); do [[ -S $sock ]] && break; sleep 0.5; done
		[[ -S $sock ]] || { echo "$sock did not appear" >&2; exit 1; }
		# One storage pool for the templates' images and the clones' overlays.
		install -d -o orcjo -g orcjo -m 0711 /home/orcjo/images
		v() { systemd-run --machine=orcjo@.host --user --quiet --collect --pipe --wait virsh -q -c qemu:///session "$@" </dev/null; }
		v pool-info orcjo >/dev/null 2>&1 || v pool-define-as orcjo dir --target /home/orcjo/images
		v pool-autostart orcjo
		v pool-info orcjo | grep -q 'State: *running' || v pool-start orcjo
		echo "libvirt socket: $sock" ;;
	esac
done
REMOTE
