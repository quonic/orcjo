#!/usr/bin/env bash
# Build the OrcJo Ubuntu 24.04 template for the libvirt provider, from Ubuntu's cloud image.
# Usage (from repo root): spikes/libvirt-template/build.sh ROOT@HOST [NAME]
# The template is a shut-off domain of the host's "orcjo" user (deploy/provider-host.sh makes it).
# NAME (default orcjo-ubuntu-2404) must not exist yet: build a new one next to the old, change the
# pool's `templates`, and remove the old one once no VM uses it.
# Same packages, runner and mailbox bootstrap as the PVE template (its vendor data is reused).
set -euo pipefail
HOST=${1:?root@host} NAME=${2:-orcjo-ubuntu-2404}
[[ $NAME =~ ^[a-z0-9-]+$ ]] || { echo "bad name: $NAME" >&2; exit 1; }
tar -c -C spikes libvirt-template/remote-build.sh ubuntu-template/orcjo-ubuntu-vendor.yml |
	ssh "$HOST" "systemd-run --machine=orcjo@.host --user --quiet --collect --pipe --wait bash -c '
		set -e; d=\$(mktemp -d); trap \"rm -rf \$d\" EXIT; tar -x -C \$d; bash \$d/libvirt-template/remote-build.sh $NAME'"
