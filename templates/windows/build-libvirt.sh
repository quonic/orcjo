#!/usr/bin/env bash
# Build the OrcJo Windows Server 2025 template for the libvirt provider: the same machine as
# build-proxmox.sh, as a shut-off UEFI domain of the host's "orcjo" user (deploy/provider-host.sh
# makes that user).
#
# Usage: templates/windows/build-libvirt.sh <stage> ROOT@HOST [NAME]
#   create     unattended install, first-logon setup, guest agent
#   provision  Git, Node.js, forgejo-runner, the tools you name, the OrcJo mailbox task
#   finalize   wait for Windows to settle, sysprep (it powers the VM off), make it the template
#   all        the three in order
#   ssh ROOT@HOST NAME [cmd]  a shell / a command in the VM
#
# For example, a template for Odin:  TOOLS=odin templates/windows/build-libvirt.sh all root@box
# TOOLS and PROVISION say what it gets besides Git, Node.js and the runner: see common.sh.
#
# NAME (default orcjo-win2025) must not exist yet: build a new one next to the old, and remove the
# old one once no VM uses it (virsh undefine --nvram, then its image in ~orcjo/images). finalize
# tags the template as built for DEFINITION (from the environment, default win2025): a pool with
# `templates = @win2025` then uses the new one by itself; a pool that names domains needs its
# `templates` changed.
# WIN_ISO is the Windows Server 2025 ISO (default ~/iso/Windows-Server-2025-Eval.iso). The
# virtio-win ISO is downloaded and checked. Both are kept in ~orcjo/iso on the host.
# Until finalize, the VM's SSH is on the host's 127.0.0.1:SSH_PORT (default 2522), through ROOT@HOST.
# SSH key and password: see common.sh.
set -euo pipefail
shopt -s inherit_errexit

STAGE=${1:?stage} HOST=${2:?root@host} NAME=${3:-orcjo-win2025}
[[ $NAME =~ ^[a-z0-9-]+$ ]] || { echo "bad name: $NAME" >&2; exit 1; }
DEFINITION=${DEFINITION:-win2025}
[[ $DEFINITION =~ ^[a-z0-9-]+$ ]] || { echo "bad definition: $DEFINITION (a-z, 0-9 and -)" >&2; exit 1; }
SSH_PORT=${SSH_PORT:-2522}
WIN_ISO=${WIN_ISO:-$HOME/iso/Windows-Server-2025-Eval.iso}
# virtio-win drivers. The archive publishes no checksum for the ISO; this is the SHA-256 of the
# file as first downloaded (2026-11-06).
VIRTIO_VERSION=0.1.302
VIRTIO_URL="https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-$VIRTIO_VERSION-1/virtio-win-$VIRTIO_VERSION.iso"
VIRTIO_SHA256=303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d
cache="${XDG_CACHE_HOME:-$HOME/.cache}/orcjo-win"
IMG=/home/orcjo/images/$NAME.qcow2 ISOS=/home/orcjo/iso
UNATTEND=$ISOS/orcjo-unattend-$NAME.iso

# as_orcjo CMD...: run a command on the host as the orcjo user, in its session (where its libvirt is).
as_orcjo() { ssh -o BatchMode=yes "$HOST" "systemd-run --machine=orcjo@.host --user --quiet --collect --pipe --wait $(printf '%q ' "$@")"; }
lv() { as_orcjo virsh -q -c qemu:///session "$@" </dev/null; }
domstate() { lv domstate "$NAME" 2>/dev/null || true; }
vm_written() { lv domblkstat "$NAME" vda | awk '$2 == "wr_bytes" { print $3 }'; }
press_enter() { lv send-key "$NAME" KEY_ENTER; }
vm_host() { [[ $(domstate) == running ]] && echo 127.0.0.1 || true; }
# shellcheck source=templates/windows/common.sh
. "$(dirname "$0")/common.sh"
SSH_OPTS+=(-o ProxyJump="$HOST" -o Port="$SSH_PORT" -o HostKeyAlias="$NAME.libvirt.orcjo")

# domain CDROMS PORT_FORWARD [TAGS]: the definition. The same hardware as on Proxmox where it matters:
# q35, UEFI without Secure Boot, host CPU, 8 cores, 16 GB without a balloon, virtio disk and
# network, standard VGA, the clock in UTC, Hyper-V enlightenments. No TPM: Windows Server needs none,
# and OrcJo's clones couldn't have one.
domain() {
	cat <<XML
<domain type='kvm'>
  <name>$NAME</name>
  <description>OrcJo Windows Server 2025 template (templates/windows/build-libvirt.sh)</description>
  ${3:+<metadata><orcjo:tags xmlns:orcjo='urn:orcjo:tags'>$3</orcjo:tags></metadata>}
  <memory unit='GiB'>16</memory>
  <vcpu>8</vcpu>
  <os firmware='efi'>
    <type arch='x86_64' machine='q35'>hvm</type>
    <firmware><feature enabled='no' name='secure-boot'/><feature enabled='no' name='enrolled-keys'/></firmware>
  </os>
  <features>
    <acpi/><apic/>
    <hyperv mode='custom'>
      <relaxed state='on'/><vapic state='on'/><spinlocks state='on' retries='8191'/><vpindex state='on'/>
      <runtime state='on'/><synic state='on'/><stimer state='on'/><frequencies state='on'/>
      <tlbflush state='on'/><ipi state='on'/>
    </hyperv>
  </features>
  <cpu mode='host-passthrough'><topology sockets='1' dies='1' clusters='1' cores='8' threads='1'/></cpu>
  <clock offset='utc'>
    <timer name='rtc' tickpolicy='catchup'/><timer name='pit' tickpolicy='delay'/>
    <timer name='hpet' present='no'/><timer name='hypervclock' present='yes'/>
  </clock>
  <pm><suspend-to-mem enabled='no'/><suspend-to-disk enabled='no'/></pm>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2' discard='unmap'/>
      <source file='$IMG'/>
      <target dev='vda' bus='virtio'/>
      <boot order='1'/>
    </disk>
$1
    <interface type='user'><backend type='passt'/><model type='virtio'/>$2</interface>
    <channel type='unix'><target type='virtio' name='org.qemu.guest_agent.0'/></channel>
    <video><model type='vga'/></video>
    <memballoon model='none'/>
    <rng model='virtio'><backend model='random'>/dev/urandom</backend></rng>
  </devices>
</domain>
XML
}
cdrom() { # cdrom FILE TARGET [BOOT_ORDER]
	echo "    <disk type='file' device='cdrom'><driver name='qemu' type='raw'/><source file='$1'/><target dev='$2' bus='sata'/><readonly/>${3:+<boot order='$3'/>}</disk>"
}
# define XML: replace the definition, keeping the UEFI variables (the domain has the same name).
define() {
	if lv dominfo "$NAME" >/dev/null 2>&1; then lv undefine "$NAME" --keep-nvram >/dev/null; fi
	# Through a file: under systemd-run, virsh can't open /dev/stdin.
	as_orcjo bash -c 'f=$(mktemp) && cat >"$f" && virsh -q -c qemu:///session define "$f" >/dev/null; rc=$?; rm -f "$f"; exit $rc' <<<"$1"
}
remove_unattend() {
	rm -f "$state/unattend.iso"
	ssh -o BatchMode=yes "$HOST" "rm -f $UNATTEND" 2>/dev/null || true
}
# upload FILE: to the host's ~orcjo/iso, unless it is there already.
upload() {
	rsync -t --chown=orcjo:orcjo --chmod=F600 "$1" "$HOST:$ISOS/$(basename "$1")"
}

cmd_create() {
	check_tools
	if lv dominfo "$NAME" >/dev/null 2>&1 || as_orcjo test -e "$IMG"; then die "$NAME exists already"; fi
	[[ -f $WIN_ISO ]] || die "no Windows ISO at $WIN_ISO (set WIN_ISO)"
	local virtio="$cache/virtio-win-$VIRTIO_VERSION.iso"
	mkdir -p "$cache"
	if [[ ! -f $virtio ]]; then
		log "downloading virtio-win $VIRTIO_VERSION"
		curl -fsSL --http1.1 --retry 5 --speed-limit 100000 --speed-time 10 -o "$virtio.part" "$VIRTIO_URL"
		mv "$virtio.part" "$virtio"
	fi
	echo "$VIRTIO_SHA256  $virtio" | sha256sum --check --quiet || die "$virtio doesn't match its pinned SHA-256"

	remove_unattend; trap remove_unattend EXIT
	make_unattend_iso "$state/unattend.iso"
	ssh -o BatchMode=yes "$HOST" "install -d -o orcjo -g orcjo -m 0700 $ISOS"
	log "copying the ISOs to $HOST"
	upload "$WIN_ISO"; upload "$virtio"
	rsync --chown=orcjo:orcjo --chmod=F600 "$state/unattend.iso" "$HOST:$UNATTEND"
	ssh -o BatchMode=yes "$HOST" "restorecon -R $ISOS 2>/dev/null || true"
	rm -f "$state/unattend.iso"

	as_orcjo qemu-img create -q -f qcow2 "$IMG" 120G
	# The disk boots first: while it is empty, the firmware goes on to the Windows ISO.
	define "$(domain "$(cdrom "$ISOS/$(basename "$WIN_ISO")" sda 2)
$(cdrom "$ISOS/$(basename "$virtio")" sdb)
$(cdrom "$UNATTEND" sdc)" "<portForward proto='tcp' address='127.0.0.1'><range start='$SSH_PORT' to='22'/></portForward>")"
	lv start "$NAME" >/dev/null; log "$NAME started"
	# The ISO's UEFI loader waits for a key ("Press any key to boot from CD or DVD").
	for _ in $(seq 1 25); do press_enter >/dev/null 2>&1 || true; sleep 1; done
	wait_for_setup
	lv change-media "$NAME" sdc --eject --live --config >/dev/null || true
	remove_unattend; trap - EXIT
}

cmd_finalize() {
	settle
	generalize
	local deadline=$((SECONDS + 1800))
	until [[ $(domstate) == "shut off" ]]; do ((SECONDS < deadline)) || generalize_failed; sleep 15; done
	log "generalized"
	define "$(domain "" "" "orcjo-template;d-$DEFINITION;b-$(date +%s)")"
	as_orcjo chmod 0440 "$IMG" # clones write to overlays, never to the template
	log "template $NAME ready ($(as_orcjo du -h "$IMG" | cut -f1))"
}

case $STAGE in
	create) cmd_create ;;
	provision) cmd_provision ;;
	finalize) cmd_finalize ;;
	all) cmd_create; cmd_provision; cmd_finalize ;;
	ssh) shift 3 2>/dev/null || shift $#; vm_ssh "$@" ;;
	*) die "unknown stage $STAGE" ;;
esac
