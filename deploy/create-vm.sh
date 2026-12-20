#!/usr/bin/env bash
# Create the VM that runs the OrcJo service: a full clone of the stock Ubuntu 24.04 cloud-init
# template, with qemu-guest-agent, libcurl and SQLite from deploy/orcjo-server-vendor.yml.
# Usage (from repo root): deploy/create-vm.sh NODE SRC_VMID [VMID] [SSH_PUBKEY]
#   NODE has the template. From the environment, with the defaults for the OrcJo service:
#   NAME=orcjo DISK=8G MEMORY=1024 TARGET=NODE (the node the VM moves to before its first start)
#   For the cache server (docs/cache.md): NAME=orcjo-cache DISK=200G MEMORY=2048
# Uses the admin token in .env (spikes/lib.sh), not OrcJo's own token. Needs root SSH to TARGET
# to place the snippet (the PVE API cannot upload snippets). Prints the VM's IPv4 address.
set -euo pipefail
. spikes/lib.sh
NODE=${1:?node} SRC=${2:?source template vmid} ID=${3:-$(pve GET cluster/nextid | tr -d '"')}
KEY=${4:-$HOME/.ssh/id_ed25519.pub}
NAME=${NAME:-orcjo} DISK=${DISK:-8G} MEMORY=${MEMORY:-1024} TARGET=${TARGET:-$NODE}
NODE_IP=$(pve GET cluster/status | jq -r --arg n "$TARGET" '.[] | select(.type=="node" and .name==$n) | .ip')
scp -q deploy/orcjo-server-vendor.yml "root@$NODE_IP:/var/lib/vz/snippets/orcjo-server-vendor.yml"
UPID=$(pve POST "nodes/$NODE/qemu/$SRC/clone" -d newid="$ID" -d name="$NAME" -d full=1 \
	--data-urlencode "description=$NAME (deploy/create-vm.sh)")
pve_wait_task "$NODE" "$UPID"
if [[ $TARGET != "$NODE" ]]; then
	UPID=$(pve POST "nodes/$NODE/qemu/$ID/migrate" -d target="$TARGET"); pve_wait_task "$NODE" "$UPID"
	NODE=$TARGET
fi
pve PUT "nodes/$NODE/qemu/$ID/resize" -d disk=scsi0 -d size="$DISK" >/dev/null
# discard: deleted files give their space back to the node's storage.
DRIVE=$(pve GET "nodes/$NODE/qemu/$ID/config" | jq -r '.scsi0')
pve PUT "nodes/$NODE/qemu/$ID/config" --data-urlencode "scsi0=$DRIVE,discard=on" -d memory="$MEMORY" -d cores=2 -d onboot=1 -d agent=1 \
	--data-urlencode "tags=orcjo;server" --data-urlencode "ciuser=ubuntu" \
	--data-urlencode "sshkeys=$(python3 -I -c 'import sys,urllib.parse;print(urllib.parse.quote(open(sys.argv[1]).read().strip(),safe=""))' "$KEY")" \
	--data-urlencode "cicustom=vendor=local:snippets/orcjo-server-vendor.yml" \
	--data-urlencode "ipconfig0=ip=dhcp" >/dev/null
UPID=$(pve POST "nodes/$NODE/qemu/$ID/status/start"); pve_wait_task "$NODE" "$UPID"
t0=$SECONDS
until ip=$(pve GET "nodes/$NODE/qemu/$ID/agent/network-get-interfaces" 2>/dev/null |
	jq -er '[.result[] | select(.name != "lo") | ."ip-addresses"[]? | select(."ip-address-type"=="ipv4") | ."ip-address"][0]' 2>/dev/null); do
	((SECONDS - t0 < 900)) || { echo "guest agent never came up" >&2; exit 1; }
	sleep 5
done
echo "vm $ID on $NODE: $ip"
