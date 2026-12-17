#!/usr/bin/env bash
# Build the OrcJo Windows Server 2025 template on Proxmox (adapted from runepad's
# tools/vm/windows/vm.sh, which builds the same machine under libvirt).
#
# Usage (repo root): spikes/windows-template/build.sh <stage> [NODE] [VMID]
#   create     unattended install from the ISOs on NODE:local, first-logon setup, guest agent
#   provision  runepad's toolchain (provision.ps1), forgejo-runner.exe, the OrcJo mailbox task
#   finalize   wait for Windows to settle, shut down, detach the install media, convert to a template
#   all        the three in order
#   ssh [cmd]  a shell / a command in the VM
#
# The ISOs must already be on NODE as local:iso/orcjo-windows-server-2025-eval.iso and
# local:iso/orcjo-virtio-win-0.1.302.iso. SSH key and Administrator password are generated on the
# first create and kept in ~/.local/share/orcjo-win (mode 700).
# Replacing a template that OrcJo uses with warm VMs (`warm = N`): its warm VMs are linked clones,
# and PVE will not delete a template that has them. Restart OrcJo with `warm = off` in [orcjo]
# first (it destroys them on its next poll), rebuild, then turn warm back on.
set -euo pipefail
shopt -s inherit_errexit
. spikes/lib.sh
here=spikes/windows-template
runepad="$HOME/Projects/runepad"

STAGE=${1:?stage} NODE=${2:-pve3} ID=${3:-9200}
NAME=orcjo-win2025
IMAGE_NAME="Windows Server 2025 SERVERSTANDARD" # Standard, Desktop Experience
WIN_ISO=orcjo-windows-server-2025-eval.iso
VIRTIO_ISO=orcjo-virtio-win-0.1.302.iso
UNATTEND_ISO=orcjo-unattend-$ID.iso
NODE_IP=$(pve GET cluster/status | python3 -I -c 'import sys,json;print([n["ip"] for n in json.load(sys.stdin) if n.get("name")==sys.argv[1]][0])' "$NODE")
state="${XDG_DATA_HOME:-$HOME/.local/share}/orcjo-win"
key="$state/id_ed25519"
t0=$SECONDS; log(){ printf '[%5ds] %s\n' $((SECONDS - t0)) "$*" >&2; }
die(){ log "$*"; exit 1; }

ssh_opts() {
	echo -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 \
		-o UserKnownHostsFile="$state/known_hosts" -o StrictHostKeyChecking=accept-new
}
# vm_ip: the VM's VLAN address, from the guest agent (empty until qemu-ga runs and DHCP is done).
vm_ip() {
	pve GET "nodes/$NODE/qemu/$ID/agent/network-get-interfaces" 2>/dev/null | python3 -I -c '
import sys,json
for i in json.load(sys.stdin)["result"]:
  for a in i.get("ip-addresses",[]):
    ip=a["ip-address"]
    if a["ip-address-type"]=="ipv4" and not ip.startswith(("127.","169.254.")): print(ip); sys.exit()' 2>/dev/null || true
}
vm_ssh() { local ip; ip=$(vm_ip); [[ -n $ip ]] || die "no IP yet"; ssh $(ssh_opts) "Administrator@$ip" "$@"; }
vm_scp() { local ip; ip=$(vm_ip); [[ -n $ip ]] || die "no IP yet"; scp -q $(ssh_opts) "${@:1:$#-1}" "Administrator@$ip:${!#}"; }
ssh_ok() { [[ -n "$(vm_ip)" ]] && vm_ssh 'exit 0' 2>/dev/null; }
wait_for_ssh() {
	local deadline=$((SECONDS + $1))
	until ssh_ok; do ((SECONDS < deadline)) || die "no SSH within $1 s"; sleep 15; done
}
vm_status() { pve GET "nodes/$NODE/qemu/$ID/status/current" | jget '["status"]'; }
reboot_vm() {
	log "rebooting"
	vm_ssh 'Restart-Computer -Force' || true
	local deadline=$((SECONDS + 600))
	while ssh_ok; do ((SECONDS < deadline)) || die "didn't go down for the reboot"; sleep 5; done
	wait_for_ssh 900
}
remove_unattend() {
	rm -rf "$state/unattend" "$state/unattend.iso"
	ssh -o BatchMode=yes "root@$NODE_IP" "rm -f /var/lib/vz/template/iso/$UNATTEND_ISO" 2>/dev/null || true
}

cmd_create() {
	pve GET "nodes/$NODE/qemu/$ID/status/current" >/dev/null 2>&1 && die "VM $ID already exists"
	mkdir -p "$state"; chmod 700 "$state"
	[[ -f $key ]] || ssh-keygen -q -t ed25519 -N '' -C "orcjo-win@$(hostname)" -f "$key"
	[[ -f $state/admin-password ]] ||
		(umask 077 && printf 'Oj-%s-7q' "$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)" >"$state/admin-password")
	rm -f "$state/known_hosts"

	# The answer file, setup.ps1, the key and the password, on a small ISO, removed however create ends.
	remove_unattend; trap remove_unattend EXIT
	local u="$state/unattend" xml password
	(umask 077 && mkdir -p "$u")
	password=$(<"$state/admin-password")
	xml=$(<"$here/autounattend.xml.in")
	xml=${xml//@IMAGE_NAME@/$IMAGE_NAME}; xml=${xml//@COMPUTER_NAME@/ORCJO-WIN2025}; xml=${xml//@ADMIN_PASSWORD@/$password}
	(umask 077 && printf '%s\n' "$xml" >"$u/autounattend.xml")
	cp "$here/setup.ps1" "$u/orcjo-setup.ps1"; cp "$key.pub" "$u/orcjo-ssh.pub"; cp "$state/admin-password" "$u/orcjo-password.txt"
	(umask 077 && xorriso -as mkisofs -quiet -J -r -V ORCJO_UNATTEND -o "$state/unattend.iso" "$u")
	rm -rf "$u"
	scp -q -o BatchMode=yes "$state/unattend.iso" "root@$NODE_IP:/var/lib/vz/template/iso/$UNATTEND_ISO"
	ssh -o BatchMode=yes "root@$NODE_IP" "chmod 600 /var/lib/vz/template/iso/$UNATTEND_ISO"
	rm -f "$state/unattend.iso"; log "unattend ISO on $NODE"

	# localtime=0: the answer file sets the time zone to UTC, and for Windows PVE would set the VM's
	# clock to the node's local time: hours off in every job, until Windows corrects it.
	local upid
	upid=$(pve POST "nodes/$NODE/qemu" -d vmid=$ID -d name=$NAME -d pool=orcjo \
		-d ostype=win11 -d localtime=0 -d machine=q35 -d bios=ovmf -d cpu=host -d cores=8 -d memory=16384 -d balloon=0 \
		--data-urlencode "efidisk0=local-zfs:1,efitype=4m,pre-enrolled-keys=0" \
		--data-urlencode "tpmstate0=local-zfs:1,version=v2.0" \
		-d scsihw=virtio-scsi-single --data-urlencode "scsi0=local-zfs:120,discard=on,iothread=1,ssd=1" \
		--data-urlencode "sata0=local:iso/$WIN_ISO,media=cdrom" \
		--data-urlencode "sata1=local:iso/$VIRTIO_ISO,media=cdrom" \
		--data-urlencode "sata2=local:iso/$UNATTEND_ISO,media=cdrom" \
		--data-urlencode "net0=virtio,bridge=vmbr0,tag=2" --data-urlencode "boot=order=scsi0;sata0" \
		-d agent=1 -d vga=std --data-urlencode "tags=orcjo;template;windows" \
		--data-urlencode "description=OrcJo Windows Server 2025 template (spikes/windows-template/build.sh)")
	pve_wait_task "$NODE" "$upid"; log "VM $ID created"
	upid=$(pve POST "nodes/$NODE/qemu/$ID/status/start"); pve_wait_task "$NODE" "$upid"; log "started"
	# The ISO's UEFI loader waits for a key ("Press any key to boot from CD or DVD").
	for _ in $(seq 1 25); do pve PUT "nodes/$NODE/qemu/$ID/sendkey" -d key=ret >/dev/null 2>&1 || true; sleep 1; done
	log "installing Windows unattended (15-30 min)"
	local deadline=$((SECONDS + 3600))
	until [[ -n "$(vm_ip)" ]]; do ((SECONDS < deadline)) || die "guest agent/IP never appeared"; sleep 20; done
	log "guest agent up, IP $(vm_ip)"
	wait_for_ssh 1800
	deadline=$((SECONDS + 900))
	until vm_ssh 'if (Test-Path C:\orcjo-setup.done) { exit 0 } else { exit 1 }' 2>/dev/null; do
		if ((SECONDS >= deadline)); then vm_ssh 'Get-Content C:\orcjo-setup.log -Tail 40' >&2 || true; die "setup.ps1 didn't finish"; fi
		sleep 10
	done
	log "Windows installed; SSH at $(vm_ip)"
	pve PUT "nodes/$NODE/qemu/$ID/config" -d delete=sata2 >/dev/null || true
	remove_unattend; trap - EXIT
}

cmd_provision() {
	local odin_tag odin_commit ols_commit runner
	odin_tag=$(tr -d '[:space:]' <"$runepad/ODIN_VERSION")
	odin_commit=$(sed -n 's/^commit: *//p' "$runepad/third_party/odin/VERSION")
	ols_commit=$(sed -n 's/^commit: *//p' "$runepad/OLS_VERSION")
	[[ "$(sed -n 's/^odin: *//p' "$runepad/OLS_VERSION")" == "$odin_tag" ]] || die "runepad's OLS_VERSION doesn't match ODIN_VERSION"
	runner=$("$runepad/tools/vm/windows/build-runner.sh")
	wait_for_ssh 600
	vm_ssh 'New-Item -ItemType Directory -Force -Path C:\runner, C:\runepad-provision, C:\orcjo | Out-Null'
	vm_scp "$runepad/tools/vm/windows/provision.ps1" 'C:/runepad-provision/provision.ps1'
	vm_scp "$runepad/tools/ci/install-ols.ps1" 'C:/runepad-provision/install-ols.ps1'
	vm_scp "$runner" 'C:/runner/forgejo-runner.exe'
	log "provisioning runepad toolchain (Git, Node.js, VS Build Tools, Odin $odin_tag, ols ${ols_commit:0:12})"
	vm_ssh "powershell -NoProfile -ExecutionPolicy Bypass -File C:\\runepad-provision\\provision.ps1 -OdinTag '$odin_tag' -OdinCommit '$odin_commit' -OlsCommit '$ols_commit'"
	vm_scp "$here/bootstrap.ps1" "$here/install-orcjo.ps1" 'C:/orcjo/'
	vm_ssh 'powershell -NoProfile -ExecutionPolicy Bypass -File C:\orcjo\install-orcjo.ps1'
	reboot_vm
	local deadline=$((SECONDS + 300))
	until vm_ssh 'if (Select-String -Quiet -Path C:\orcjo\bootstrap.log -Pattern "waiting for a job") { exit 0 } else { exit 1 }' 2>/dev/null; do
		((SECONDS < deadline)) || die "bootstrap task didn't start at logon"; sleep 10
	done
	vm_ssh 'C:\runner\forgejo-runner.exe --version; git --version; node --version; odin version'
	log "provisioned; the mailbox task is waiting in the interactive session"
}

# settle: wait until Windows has done its one-off work after the installation (component servicing,
# Defender's first scan). What the template hasn't finished, every job's VM would do again. Some of
# it starts eight minutes after boot, so quiet counts only after fifteen.
settle() {
	log "waiting for Windows to settle (15 min or more)"
	local deadline=$((SECONDS + 3600))
	# In a subshell: vm_ssh ends the script if the VM's address can't be read, and once is no reason.
	until (vm_ssh '
		function Busy { (Get-Process TiWorker, MsMpEng, mscorsvw -ErrorAction SilentlyContinue | Measure-Object CPU -Sum).Sum }
		$up = (Get-Counter "\System\System Up Time").CounterSamples[0].CookedValue
		$a = Busy; Start-Sleep 60; $used = (Busy) - $a
		if ($up -ge 900 -and $used -ge 0 -and $used -lt 5) { exit 0 } else { exit 1 }') 2>/dev/null; do
		((SECONDS < deadline)) || die "Windows didn't settle"
		sleep 15
	done
	log "settled"
}

cmd_finalize() {
	settle
	# Clear the bootstrap's log from the template, then shut down cleanly.
	vm_ssh 'Remove-Item -Force -ErrorAction SilentlyContinue C:\orcjo\bootstrap.log' || true
	local upid
	upid=$(pve POST "nodes/$NODE/qemu/$ID/status/shutdown" -d timeout=600); pve_wait_task "$NODE" "$upid"
	[[ $(vm_status) == stopped ]] || die "VM didn't stop"
	pve PUT "nodes/$NODE/qemu/$ID/config" -d delete=sata0,sata1,sata2 --data-urlencode "boot=order=scsi0" >/dev/null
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
