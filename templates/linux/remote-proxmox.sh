#!/usr/bin/env bash
# The part of build-proxmox.sh that runs on the node, as root.
set -euo pipefail
export LC_ALL=C
ID=$1 DISTRO=$2 NET=$3 STORAGE=$4 POOL=$5 VGA=$6 DEFINITION=$7 SUFFIX=${8:-} HERE=$(cd "$(dirname "$0")" && pwd)
NAME=orcjo-${DISTRO//./}$SUFFIX SNIPPET=orcjo-build-$1.yml
. "$HERE/distro.sh"
t0=$SECONDS; el() { printf '[%4ds] %s\n' $((SECONDS - t0)) "$*"; }
CREATED='' DONE=''
cleanup() {
	rm -f "/var/lib/vz/snippets/$SNIPPET"
	[[ $DONE || ! $CREATED ]] || { qm stop "$ID"; qm destroy "$ID" --purge 1; } >/dev/null 2>&1 || true
}
trap cleanup EXIT
gexec() { # gexec SHELL_COMMAND -> runs it in the guest, prints its output, returns its status
	local r
	r=$(qm guest exec "$ID" --timeout 1500 -- /bin/sh -c "$1") || return 125
	python3 -I -c 'import sys,json
d=json.loads(sys.argv[1]); print((d.get("out-data","")+d.get("err-data",""))[-4000:],end=""); sys.exit(d.get("exitcode",124))' "$r"
}

fetch_image "$DISTRO" "$HERE/image.qcow2"; el "cloud image downloaded"
# The build's vendor data. The template keeps none of it, and no credentials.
install -D -m 0644 "$HERE/cloud-config.yml" "/var/lib/vz/snippets/$SNIPPET"
qm create "$ID" --name "$NAME" --pool "$POOL" --tags "orcjo;template" --ostype l26 \
	--description "OrcJo $DISTRO template (templates/linux/build-proxmox.sh, $(date +%F))" \
	--memory 4096 --cores 2 --cpu host --agent enabled=1 --serial0 socket --vga "$VGA" \
	--net0 "virtio,$NET" --ipconfig0 ip=dhcp --cicustom "vendor=local:snippets/$SNIPPET"
CREATED=1
qm set "$ID" --scsihw virtio-scsi-pci --scsi0 "$STORAGE:0,import-from=$HERE/image.qcow2,discard=on" \
	--ide2 "$STORAGE:cloudinit" --boot order=scsi0 >/dev/null
qm disk resize "$ID" scsi0 20G >/dev/null; el "vm $ID made"
qm start "$ID" >/dev/null 2>&1; el "started"
# Wait for the cloud-config's last step, not for the agent: the agent may be there before it (and be
# restarted by it), and on Fedora it can't run or read much until then.
until gexec 'test -f /etc/orcjo/template-ready' >/dev/null 2>&1; do
	((SECONDS - t0 < 1200)) || { echo "the cloud-config did not finish" >&2; gexec "$WHY" >&2; exit 1; }
	sleep 3
done
# 2: done, with warnings from the distro's or the host's side of cloud-init. CHECK covers ours.
rc=0; gexec 'cloud-init status --wait --long' || rc=$?
[[ $rc == 0 || $rc == 2 ]] || { gexec "$WHY" >&2; exit 1; }
el "cloud-init finished"
gexec "$CHECK"
gexec "$RESET"; el "cloud-init reset"
qm shutdown "$ID" --timeout 120; el "shut down"
# ciupgrade=0: clones skip the package upgrade on first boot. The template was upgraded just now.
# The tags say what it was built for and when: a pool with `templates = @DEFINITION` takes the newest.
qm set "$ID" --delete cicustom --ciupgrade 0 --tags "orcjo;template;orcjo-template;d-$DEFINITION;b-$(date +%s)" >/dev/null
qm template "$ID" >/dev/null
DONE=1; el "template $ID ($NAME) ready on $(hostname)"
