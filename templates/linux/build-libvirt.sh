#!/usr/bin/env bash
# Build an OrcJo Linux template for the libvirt provider, from the distro's own cloud image.
# Usage: templates/linux/build-libvirt.sh ROOT@HOST DISTRO [NAME]
#   DISTRO is one of those in distro.sh, for example fedora-45.
# The template is a shut-off domain of the host's "orcjo" user (deploy/provider-host.sh makes it).
# NAME (default orcjo-DISTRO, without dots) must not exist yet: build a new one next to the old,
# and remove the old one once no VM uses it. The template is tagged as built for DEFINITION (from
# the environment; default: DISTRO without dots). A pool with `templates = @DEFINITION` then uses
# the new one by itself; a pool that names domains needs its `templates` changed.
# Same packages, runner and mailbox bootstrap as the Proxmox template.
set -euo pipefail
HOST=${1:?root@host} DISTRO=${2:?distro}
NAME=${3:-orcjo-${DISTRO//./}}
DEFINITION=${DEFINITION:-${DISTRO//./}}
[[ $DISTRO =~ ^[a-z0-9.-]+$ ]] || { echo "bad distro: $DISTRO" >&2; exit 1; }
[[ $NAME =~ ^[a-z0-9-]+$ ]] || { echo "bad name: $NAME" >&2; exit 1; }
[[ $DEFINITION =~ ^[a-z0-9-]+$ ]] || { echo "bad definition: $DEFINITION (a-z, 0-9 and -)" >&2; exit 1; }
cd "$(dirname "$0")"
tar -c distro.sh remote-libvirt.sh cloud-config.yml |
	ssh "$HOST" "systemd-run --machine=orcjo@.host --user --quiet --collect --pipe --wait bash -c '
		set -e; d=\$(mktemp -d); trap \"rm -rf \$d\" EXIT; tar -x -C \$d; bash \$d/remote-libvirt.sh $DISTRO $NAME $DEFINITION'"
