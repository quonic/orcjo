#!/usr/bin/env bash
# Build the OrcJo Ubuntu 24.04 template on a PVE node from the stock cloud-init template.
# Usage (from repo root): spikes/ubuntu-template/build.sh [NODE] [SRC_VMID] [NEW_VMID] [BUILD_NODE]
# Clones SRC on NODE; if BUILD_NODE differs, migrates the clone there (offline) before first boot.
# Needs the snippet spikes/ubuntu-template/orcjo-ubuntu-vendor.yml copied to
# /var/lib/vz/snippets/ on BUILD_NODE (the PVE API cannot upload snippets).
# Replacing a template that OrcJo uses with warm VMs (`warm = N`): its warm VMs are linked clones,
# and PVE will not delete a template that has them. Restart OrcJo with `warm = off` in [orcjo]
# first (it destroys them on its next poll), rebuild, then turn warm back on.
set -euo pipefail
. spikes/lib.sh
NODE=${1:-pve1} SRC=${2:-999} ID=${3:-9100} BUILD_NODE=${4:-${1:-pve1}}
t0=$SECONDS; el(){ printf '[%4ds] %s\n' $((SECONDS - t0)) "$*"; }
gexec() { # gexec CMD... -> runs in guest via agent, waits, prints exit code + output
	local args=() pid st
	for a in "$@"; do args+=(--data-urlencode "command=$a"); done
	pid=$(pve POST "nodes/$NODE/qemu/$ID/agent/exec" "${args[@]}" | jget '["pid"]')
	for _ in $(seq 1 600); do
		st=$(pve GET "nodes/$NODE/qemu/$ID/agent/exec-status?pid=$pid")
		if [[ $(jget '["exited"]' <<<"$st") == 1 ]]; then
			python3 -I -c 'import sys,json;d=json.loads(sys.argv[1]);print("exit",d.get("exitcode"));print(d.get("out-data","")[-2000:],end="");print(d.get("err-data","")[-2000:],end="")' "$st"
			return "$(jget '.get("exitcode",1)' <<<"$st")"
		fi
		sleep 1
	done
	return 124
}
UPID=$(pve POST "nodes/$NODE/qemu/$SRC/clone" -d newid=$ID -d name=orcjo-ubuntu-2404 -d full=1 -d pool=orcjo \
	--data-urlencode "description=OrcJo Ubuntu 24.04 template (built from $SRC by spikes/ubuntu-template/build.sh)")
pve_wait_task "$NODE" "$UPID"; el "full clone $SRC -> $ID"
pve PUT "nodes/$NODE/qemu/$ID/resize" -d disk=scsi0 -d size=20G >/dev/null; el "disk resized to 20G"
if [[ $BUILD_NODE != "$NODE" ]]; then
	UPID=$(pve POST "nodes/$NODE/qemu/$ID/migrate" -d target=$BUILD_NODE -d with-local-disks=1)
	pve_wait_task "$NODE" "$UPID"; el "migrated $ID to $BUILD_NODE"
	NODE=$BUILD_NODE
fi
pve PUT "nodes/$NODE/qemu/$ID/config" --data-urlencode "tags=orcjo;template" \
	--data-urlencode "cicustom=vendor=local:snippets/orcjo-ubuntu-vendor.yml" \
	--data-urlencode "ipconfig0=ip=dhcp" >/dev/null; el "cloud-init vendor snippet attached"
UPID=$(pve POST "nodes/$NODE/qemu/$ID/status/start"); pve_wait_task "$NODE" "$UPID"; el "started"
until pve POST "nodes/$NODE/qemu/$ID/agent/ping" >/dev/null 2>&1; do
	((SECONDS - t0 < 900)) || { echo "agent never came up" >&2; exit 1; }
	sleep 5
done; el "guest agent up"
gexec cloud-init status --wait --long; el "cloud-init finished"
gexec sh -c 'test -f /etc/orcjo/template-ready && test -f /etc/needrestart/conf.d/orcjo.conf && systemctl is-enabled orcjo-bootstrap.service && /usr/local/bin/forgejo-runner --version && git --version && df -h / | tail -1'
gexec sh -c 'cloud-init clean --logs --machine-id --seed && rm -f /etc/ssh/ssh_host_* && sync'; el "cloud-init reset"
UPID=$(pve POST "nodes/$NODE/qemu/$ID/status/shutdown" -d timeout=120); pve_wait_task "$NODE" "$UPID"; el "shut down"
# ciupgrade=0: clones skip apt upgrade on first boot (faster, and needrestart restarts nothing, #9).
# The template itself was upgraded above, while it was built.
pve PUT "nodes/$NODE/qemu/$ID/config" -d delete=cicustom -d ciupgrade=0 >/dev/null
UPID=$(pve POST "nodes/$NODE/qemu/$ID/template"); [[ $UPID == null ]] || pve_wait_task "$NODE" "$UPID"; el "converted to template $ID"
