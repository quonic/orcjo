#!/usr/bin/env bash
# The part of build.sh that runs on the libvirt host, as the orcjo user.
set -euo pipefail
NAME=$1 HERE=$(dirname "$0")/..
export LC_ALL=C LIBVIRT_DEFAULT_URI=qemu:///session
IMG=~/images/$NAME.qcow2 BASE=https://cloud-images.ubuntu.com/noble/current FILE=noble-server-cloudimg-amd64.img
t0=$SECONDS; el() { printf '[%4ds] %s\n' $((SECONDS - t0)) "$*"; }
if virsh dominfo "$NAME" >/dev/null 2>&1 || [[ -e $IMG ]]; then echo "$NAME exists already" >&2; exit 1; fi
WORK=$(mktemp -d ~/build-XXXXXX); DONE=
cleanup() {
	rm -rf "$WORK"
	[[ $DONE ]] || { virsh destroy "$NAME" >/dev/null 2>&1; virsh undefine "$NAME" >/dev/null 2>&1; rm -f "$IMG"; } || true
}
trap cleanup EXIT

mkdir -p ~/images ~/cache
sum=$(curl -fsSL "$BASE/SHA256SUMS" | awk -v f="*$FILE" '$2 == f {print $1}')
[[ $sum ]] || { echo "no checksum for $FILE" >&2; exit 1; }
echo "$sum  $HOME/cache/$FILE" | sha256sum -c --status 2>/dev/null || curl -fsSL -o ~/cache/$FILE "$BASE/$FILE"
echo "$sum  $HOME/cache/$FILE" | sha256sum -c --status; el "cloud image $sum"
qemu-img convert -O qcow2 ~/cache/$FILE "$IMG"; qemu-img resize -q "$IMG" 20G

# The PVE template's vendor data as user data. It is upgraded here, so clones need no apt run.
{ cat "$HERE/ubuntu-template/orcjo-ubuntu-vendor.yml"; echo "package_upgrade: true"; } > "$WORK/user-data"
printf 'instance-id: build\nlocal-hostname: %s\n' "$NAME" > "$WORK/meta-data"
xorriso -as genisoimage -quiet -V cidata -J -r -o "$WORK/seed.iso" "$WORK/user-data" "$WORK/meta-data" 2>/dev/null

# OrcJo replaces ORCJO_ID by the clone's name. cloud-init reads it from the SMBIOS serial number,
# as the hostname and as the instance ID that makes it set up the clone as a new machine.
domain() { # domain EXTRA_DEVICES SERIAL
	cat <<XML
<domain type='kvm'>
  <name>$NAME</name>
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
until agent '{"execute":"guest-ping"}' >/dev/null 2>&1; do
	((SECONDS - t0 < 900)) || { echo "agent never came up" >&2; exit 1; }
	sleep 2
done; el "guest agent up"
gexec 'cloud-init status --wait --long'; el "cloud-init finished"
gexec 'test -f /etc/orcjo/template-ready && test -f /etc/needrestart/conf.d/orcjo.conf && systemctl is-enabled orcjo-bootstrap.service && /usr/local/bin/forgejo-runner --version && git --version && df -h / | tail -1'
gexec 'cloud-init clean --logs --machine-id --seed && rm -f /etc/ssh/ssh_host_* && sync && fstrim -a'; el "cloud-init reset"
virsh -q shutdown "$NAME"
for _ in $(seq 60); do [[ $(virsh domstate "$NAME") == "shut off" ]] && break; sleep 1; done
[[ $(virsh domstate "$NAME") == "shut off" ]] || { echo "did not shut down" >&2; exit 1; }
domain "" "ds=nocloud;h=ORCJO_ID;i=ORCJO_ID" > "$WORK/template.xml"
virsh -q undefine "$NAME"
virsh -q define "$WORK/template.xml"
chmod 0440 "$IMG" # clones write to overlays, never to the template
DONE=1; el "template $NAME ready ($(du -h "$IMG" | cut -f1))"
