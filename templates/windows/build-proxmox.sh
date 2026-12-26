#!/usr/bin/env bash
# Build the OrcJo Windows Server 2025 template on Proxmox (adapted from runepad's
# tools/vm/windows/vm.sh). build-libvirt.sh builds the same machine for the libvirt provider.
# OrcJo builds a Windows template itself too (a [template.NAME] section with base = windows-2025,
# see docs/providers.md): the same machine, with your own tools in place of runepad's and without
# SSH access. It shares setup.ps1, bootstrap.ps1, install-orcjo.ps1 and the answer files with
# this script; build.ps1 and provision.ps1 are its own.
#
# Usage (repo root): templates/windows/build-proxmox.sh <stage> [NODE] [VMID]
#   create     unattended install from the ISOs on NODE:local, first-logon setup, guest agent
#   provision  runepad's toolchain (provision.ps1), forgejo-runner.exe, the OrcJo mailbox task
#   finalize   wait for Windows to settle, sysprep (it powers the VM off), detach the install media,
#              convert to a template
#   all        the three in order
#   ssh [cmd]  a shell / a command in the VM
#
# The ISOs must already be on NODE as local:iso/orcjo-windows-server-2025-eval.iso and
# local:iso/orcjo-virtio-win-0.1.302.iso. SSH key and password: see common.sh.
# Replacing a template that OrcJo uses with warm VMs (`warm = N`): its warm VMs are linked clones,
# and PVE will not delete a template that has them. Restart OrcJo with `warm = off` in [orcjo]
# first (it destroys them on its next poll), rebuild, then turn warm back on.
# To generalize a template built before sysprep: full-clone it, start the clone, `finalize` it.
# finalize tags the template as built for DEFINITION (from the environment, default win2025): a pool
# with `templates = @win2025` then uses the newest one on each node by itself.
set -euo pipefail
shopt -s inherit_errexit
. spikes/lib.sh

STAGE=${1:?stage} NODE=${2:-pve3} ID=${3:-9200}
NAME=orcjo-win2025
DEFINITION=${DEFINITION:-win2025}
[[ $DEFINITION =~ ^[a-z0-9-]+$ ]] || { echo "bad definition: $DEFINITION (a-z, 0-9 and -)" >&2; exit 1; }
WIN_ISO=orcjo-windows-server-2025-eval.iso
VIRTIO_ISO=orcjo-virtio-win-0.1.302.iso
UNATTEND_ISO=orcjo-unattend-$ID.iso
NODE_IP=$(pve GET cluster/status | python3 -I -c 'import sys,json;print([n["ip"] for n in json.load(sys.stdin) if n.get("name")==sys.argv[1]][0])' "$NODE")

# vm_host: the VM's VLAN address, from the guest agent (empty until qemu-ga runs and DHCP is done).
vm_host() {
	pve GET "nodes/$NODE/qemu/$ID/agent/network-get-interfaces" 2>/dev/null | python3 -I -c '
import sys,json
for i in json.load(sys.stdin)["result"]:
  for a in i.get("ip-addresses",[]):
    ip=a["ip-address"]
    if a["ip-address-type"]=="ipv4" and not ip.startswith(("127.","169.254.")): print(ip); sys.exit()' 2>/dev/null || true
}
vm_written() { pve GET "nodes/$NODE/qemu/$ID/status/current" | jget '["diskwrite"]'; }
press_enter() { pve PUT "nodes/$NODE/qemu/$ID/sendkey" -d key=ret; }
# shellcheck source=templates/windows/common.sh
. templates/windows/common.sh
vm_status() { pve GET "nodes/$NODE/qemu/$ID/status/current" | jget '["status"]'; }
remove_unattend() {
	rm -f "$state/unattend.iso"
	ssh -o BatchMode=yes "root@$NODE_IP" "rm -f /var/lib/vz/template/iso/$UNATTEND_ISO" 2>/dev/null || true
}

cmd_create() {
	pve GET "nodes/$NODE/qemu/$ID/status/current" >/dev/null 2>&1 && die "VM $ID already exists"
	remove_unattend; trap remove_unattend EXIT
	make_unattend_iso "$state/unattend.iso"
	rm -f "$state/known_hosts"
	scp -q -o BatchMode=yes "$state/unattend.iso" "root@$NODE_IP:/var/lib/vz/template/iso/$UNATTEND_ISO"
	ssh -o BatchMode=yes "root@$NODE_IP" "chmod 600 /var/lib/vz/template/iso/$UNATTEND_ISO"
	rm -f "$state/unattend.iso"; log "unattend ISO on $NODE"
	# localtime=0: the answer file sets the time zone to UTC, and for Windows PVE would set the VM's
	# clock to the node's local time: hours off in every job, until Windows corrects it.
	local upid
	upid=$(pve POST "nodes/$NODE/qemu" -d vmid="$ID" -d name="$NAME" -d pool=orcjo \
		-d ostype=win11 -d localtime=0 -d machine=q35 -d bios=ovmf -d cpu=host -d cores=8 -d memory=16384 -d balloon=0 \
		--data-urlencode "efidisk0=local-zfs:1,efitype=4m,pre-enrolled-keys=0" \
		--data-urlencode "tpmstate0=local-zfs:1,version=v2.0" \
		-d scsihw=virtio-scsi-single --data-urlencode "scsi0=local-zfs:120,discard=on,iothread=1,ssd=1" \
		--data-urlencode "sata0=local:iso/$WIN_ISO,media=cdrom" \
		--data-urlencode "sata1=local:iso/$VIRTIO_ISO,media=cdrom" \
		--data-urlencode "sata2=local:iso/$UNATTEND_ISO,media=cdrom" \
		--data-urlencode "net0=virtio,bridge=vmbr0,tag=2" --data-urlencode "boot=order=scsi0;sata0" \
		-d agent=1 -d vga=std --data-urlencode "tags=orcjo;template;windows" \
		--data-urlencode "description=OrcJo Windows Server 2025 template (templates/windows/build-proxmox.sh)")
	pve_wait_task "$NODE" "$upid"; log "VM $ID created"
	upid=$(pve POST "nodes/$NODE/qemu/$ID/status/start"); pve_wait_task "$NODE" "$upid"; log "started"
	# The ISO's UEFI loader waits for a key ("Press any key to boot from CD or DVD").
	for _ in $(seq 1 25); do press_enter >/dev/null 2>&1 || true; sleep 1; done
	local deadline=$((SECONDS + 3600))
	until [[ -n "$(vm_host)" ]]; do ((SECONDS < deadline)) || die "guest agent/IP never appeared"; unstick; sleep 20; done
	log "guest agent up, IP $(vm_host)"
	wait_for_setup
	pve PUT "nodes/$NODE/qemu/$ID/config" -d delete=sata2 >/dev/null || true
	remove_unattend; trap - EXIT
}

cmd_finalize() {
	settle
	generalize
	local deadline=$((SECONDS + 1800)) upid
	until [[ $(vm_status) == stopped ]]; do ((SECONDS < deadline)) || generalize_failed; sleep 15; done
	log "generalized"
	pve PUT "nodes/$NODE/qemu/$ID/config" -d delete=sata0,sata1,sata2 --data-urlencode "boot=order=scsi0" \
		--data-urlencode "tags=orcjo;template;windows;orcjo-template;d-$DEFINITION;b-$(date +%s)" >/dev/null
	upid=$(pve POST "nodes/$NODE/qemu/$ID/template"); [[ $upid == null ]] || pve_wait_task "$NODE" "$upid"
	log "template $ID ready"
}

case $STAGE in
	create) cmd_create ;;
	provision) cmd_provision ;;
	finalize) cmd_finalize ;;
	all) cmd_create; cmd_provision; cmd_finalize ;;
	ssh) shift 3 2>/dev/null || shift $#; vm_ssh "$@" ;;
	*) die "unknown stage $STAGE" ;;
esac
