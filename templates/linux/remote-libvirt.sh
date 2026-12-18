#!/usr/bin/env bash
# The part of build-libvirt.sh that runs on the libvirt host, as the orcjo user.
set -euo pipefail
DISTRO=$1 NAME=$2 DEFINITION=$3 HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/distro.sh"
export LC_ALL=C LIBVIRT_DEFAULT_URI=qemu:///session
IMG=~/images/$NAME.qcow2
t0=$SECONDS; el() { printf '[%4ds] %s\n' $((SECONDS - t0)) "$*"; }
if virsh dominfo "$NAME" >/dev/null 2>&1 || [[ -e $IMG ]]; then echo "$NAME exists already" >&2; exit 1; fi
WORK=$(mktemp -d ~/build-XXXXXX); DONE=
cleanup() {
	rm -rf "$WORK"
	[[ $DONE ]] || { virsh destroy "$NAME" >/dev/null 2>&1; virsh undefine "$NAME" >/dev/null 2>&1; rm -f "$IMG"; } || true
}
trap cleanup EXIT

mkdir -p ~/images ~/cache
fetch_image "$DISTRO" ~/cache/"$DISTRO.qcow2"; el "cloud image downloaded"
qemu-img convert -O qcow2 ~/cache/"$DISTRO.qcow2" "$IMG"; qemu-img resize -q "$IMG" 20G

cp "$HERE/cloud-config.yml" "$WORK/user-data"
printf 'instance-id: build\nlocal-hostname: %s\n' "$NAME" > "$WORK/meta-data"
xorriso -as genisoimage -quiet -V cidata -J -r -o "$WORK/seed.iso" "$WORK/user-data" "$WORK/meta-data" 2>/dev/null

# OrcJo replaces ORCJO_ID by the clone's name. cloud-init reads it from the SMBIOS serial number,
# as the hostname and as the instance ID that makes it set up the clone as a new machine.
# dsmode=net: without it cloud-init does everything before D-Bus is up, where Fedora can't set a
# hostname.
domain() { # domain EXTRA_DEVICES SERIAL [TAGS]
	cat <<XML
<domain type='kvm'>
  <name>$NAME</name>
  ${3:+<metadata><orcjo:tags xmlns:orcjo='urn:orcjo:tags'>$3</orcjo:tags></metadata>}
  <memory unit='GiB'>4</memory>
  <vcpu>2</vcpu>
  <sysinfo type='smbios'><system><entry name='serial'>$2</entry></system></sysinfo>
  <os><type arch='x86_64' machine='q35'>hvm</type><boot dev='hd'/><smbios mode='sysinfo'/></os>
  <features><acpi/><apic/></features>
  <cpu mode='host-passthrough'/>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2' discard='unmap'/>
      <source file='$IMG'/>
      <target dev='vda' bus='virtio'/>
    </disk>
    $1
    <interface type='user'><backend type='passt'/><model type='virtio'/></interface>
    <channel type='unix'><target type='virtio' name='org.qemu.guest_agent.0'/></channel>
    <serial type='pty'/><console type='pty'/>
    <rng model='virtio'><backend model='random'>/dev/urandom</backend></rng>
  </devices>
</domain>
XML
}
domain "<disk type='file' device='cdrom'><source file='$WORK/seed.iso'/><target dev='sda' bus='sata'/><readonly/></disk>" "build" > "$WORK/build.xml"
virsh -q define "$WORK/build.xml"; virsh -q start "$NAME"; el "started"

agent() { virsh qemu-agent-command "$NAME" "$1" --timeout 10; }
gexec() { # gexec SHELL_COMMAND -> runs it in the guest, prints its output, returns its status
	local pid st
	pid=$(agent "$(jq -nc --arg c "$1" '{execute:"guest-exec",arguments:{path:"/bin/sh",arg:["-c",$c],"capture-output":true}}')" | jq .return.pid)
	[[ $pid =~ ^[0-9]+$ ]] || return 125
	for _ in $(seq 900); do
		st=$(agent "{\"execute\":\"guest-exec-status\",\"arguments\":{\"pid\":$pid}}")
		if [[ $(jq .return.exited <<<"$st") == true ]]; then
			jq -r '(.return["out-data"] // "", .return["err-data"] // "") | @base64d' <<<"$st"
			return "$(jq '.return.exitcode // 1' <<<"$st")"
		fi
		sleep 1
	done
	return 124
}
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
virsh -q shutdown "$NAME"
for _ in $(seq 60); do [[ $(virsh domstate "$NAME") == "shut off" ]] && break; sleep 1; done
[[ $(virsh domstate "$NAME") == "shut off" ]] || { echo "did not shut down" >&2; exit 1; }
# The tags say what it was built for and when: a pool with `templates = @DEFINITION` takes the newest.
domain "" "ds=nocloud;dsmode=net;h=ORCJO_ID;i=ORCJO_ID" "orcjo-template;d-$DEFINITION;b-$(date +%s)" > "$WORK/template.xml"
virsh -q undefine "$NAME"
virsh -q define "$WORK/template.xml"
chmod 0440 "$IMG" # clones write to overlays, never to the template
DONE=1; el "template $NAME ready ($(du -h "$IMG" | cut -f1))"
