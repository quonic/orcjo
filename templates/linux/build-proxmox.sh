#!/usr/bin/env bash
# Build an OrcJo Linux template on a Proxmox VE node, from the distro's own cloud image.
# Usage: templates/linux/build-proxmox.sh ROOT@NODE VMID DISTRO
#   DISTRO is one of those in distro.sh, for example fedora-45. VMID must be free in the cluster.
# Settings, from the environment:
#   NET=bridge=vmbr0      the VMs' network, for example bridge=vmbr0,tag=10 for VLAN 10
#   STORAGE=local-zfs     where the template's disk goes (linked clones need ZFS, LVM-thin, ...)
#   POOL=orcjo            the PVE resource pool named in OrcJo's [provider.NAME]
#   VGA=serial0           virtio-gl gives the VMs a GPU, the node's own through virgl
#   SUFFIX=               goes after the template's name, for example -gpu
#   DEFINITION=           what the template is tagged as built for (default: DISTRO without dots,
#                         then SUFFIX, for example fedora-45-gpu)
# The node's storage "local" must allow snippets.
# Build one template per node and distro, next to the old ones. A pool with `templates = @DEFINITION`
# then uses the new one by itself; a pool that names VMIDs needs its `templates` changed.
# PVE will not delete an old template while it has linked clones, such as OrcJo's warm VMs. OrcJo
# replaces those itself once the template is no longer one of the pool's.
set -euo pipefail
HOST=${1:?root@node} ID=${2:?vmid} DISTRO=${3:?distro}
NET=${NET:-bridge=vmbr0} STORAGE=${STORAGE:-local-zfs} POOL=${POOL:-orcjo} VGA=${VGA:-serial0} SUFFIX=${SUFFIX:-}
DEFINITION=${DEFINITION:-${DISTRO//./}$SUFFIX}
[[ $ID =~ ^[0-9]+$ ]] || { echo "bad vmid: $ID" >&2; exit 1; }
for v in "$DISTRO" "$NET" "$STORAGE" "$POOL" "$VGA" "x$SUFFIX"; do
	[[ $v =~ ^[A-Za-z0-9_.,=:-]+$ ]] || { echo "bad value: $v" >&2; exit 1; }
done
[[ $DEFINITION =~ ^[a-z0-9-]+$ ]] || { echo "bad definition: $DEFINITION (a-z, 0-9 and -)" >&2; exit 1; }
cd "$(dirname "$0")"
tar -c distro.sh remote-proxmox.sh cloud-config.yml |
	ssh "$HOST" "set -e; d=\$(mktemp -d /var/tmp/orcjo-build-XXXXXX); trap 'rm -rf \$d' EXIT; tar -x --no-same-owner -C \$d
		bash \$d/remote-proxmox.sh $ID $DISTRO $NET $STORAGE $POOL $VGA $DEFINITION $SUFFIX"
