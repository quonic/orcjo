package orcjo

// Building a Linux template on a libvirt host, as templates/linux/build-libvirt.sh does with a
// shell there. OrcJo has no shell on the host, only libvirt's socket, so it fetches the distro's
// cloud image itself, checks it, and hands it to libvirt as the new template's disk. A VM boots
// from it with the build's cloud-config (a NoCloud seed image, image_files.odin), and when that
// has done its work the VM's definition is replaced by the template's.
//
// Everything of a build is in the provider's storage pool, which must be a directory: the disk,
// named after the domain as a job VM's is, and the seed while the build runs.

import "base:runtime"
import "core:crypto"
import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"

LV_BUILD_CORES :: 2
LV_BUILD_DISK :: "20G"
LV_UPLOAD_TIMEOUT :: 30 * 60 // seconds

// What cloud-init reads from the SMBIOS serial number of a job VM: OrcJo replaces ORCJO_ID by the
// VM's name, which is its host name and the instance ID that makes cloud-init set it up as a new
// machine. dsmode=net: without it cloud-init does everything before D-Bus is up, where Fedora
// can't set a host name.
LV_TEMPLATE_SERIAL :: "ds=nocloud;dsmode=net;h=" + LV_PLACEHOLDER + ";i=" + LV_PLACEHOLDER

// lv_template_name: the name of a new template's domain. A new one never takes an old one's
// name: the old one stays until nothing is made from it.
lv_template_name :: proc(definition: string, now: time.Time) -> string {
	year, month, day := time.date(now)
	hour, minute, second := time.clock(now)
	return fmt.tprintf("orcjo-%s-%04d%02d%02d-%02d%02d%02d", definition, year, int(month), day, hour, minute, second)
}

Lv_Build_Domain :: struct {
	name, uuid:  string,
	description: string,
	tags:        string,
	serial:      string, // the SMBIOS serial number
	disk:        string, // the path of its disk
	seed:        string, // the path of the seed image, or "" for none
	system:      bool, // the host's own libvirt: a network of the host, not passt
}

// lv_build_xml writes the definition of a VM that is being built, or of a template. The same as
// templates/linux/remote-libvirt.sh makes: keep the two in step.
lv_build_xml :: proc(d: Lv_Build_Domain) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "<domain type='kvm'>\n  <name>%s</name>\n  <uuid>%s</uuid>\n  <description>%s</description>\n", xml_escape(d.name), d.uuid, xml_escape(d.description))
	fmt.sbprintf(&b, "  <metadata><orcjo:tags xmlns:orcjo='%s'>%s</orcjo:tags></metadata>\n", LV_TAGS, xml_escape(d.tags))
	fmt.sbprintf(&b, "  <memory unit='MiB'>%d</memory>\n  <vcpu>%d</vcpu>\n", LINUX_BUILD_MEMORY, LV_BUILD_CORES)
	fmt.sbprintf(&b, "  <sysinfo type='smbios'><system><entry name='serial'>%s</entry></system></sysinfo>\n", xml_escape(d.serial))
	strings.write_string(&b, "  <os><type arch='x86_64' machine='q35'>hvm</type><boot dev='hd'/><smbios mode='sysinfo'/></os>\n")
	strings.write_string(&b, "  <features><acpi/><apic/></features>\n  <cpu mode='host-passthrough'/>\n  <devices>\n")
	fmt.sbprintf(&b, "    <disk type='file' device='disk'>\n      <driver name='qemu' type='qcow2' discard='unmap'/>\n      <source file='%s'/>\n      <target dev='vda' bus='virtio'/>\n    </disk>\n", xml_escape(d.disk))
	if d.seed != "" {
		fmt.sbprintf(&b, "    <disk type='file' device='cdrom'>\n      <driver name='qemu' type='raw'/>\n      <source file='%s'/>\n      <target dev='sda' bus='sata'/>\n      <readonly/>\n    </disk>\n", xml_escape(d.seed))
	}
	if d.system {
		strings.write_string(&b, "    <interface type='network'><source network='default'/><model type='virtio'/></interface>\n")
	} else {
		strings.write_string(&b, "    <interface type='user'><backend type='passt'/><model type='virtio'/></interface>\n")
	}
	strings.write_string(&b, "    <channel type='unix'><target type='virtio' name='org.qemu.guest_agent.0'/></channel>\n")
	strings.write_string(&b, "    <serial type='pty'/><console type='pty'/>\n")
	strings.write_string(&b, "    <rng model='virtio'><backend model='random'>/dev/urandom</backend></rng>\n  </devices>\n</domain>\n")
	return strings.to_string(b)
}

@(private = "file")
random_uuid :: proc() -> string {
	r: [16]u8
	crypto.rand_bytes(r[:])
	r[6] = r[6] & 0x0f | 0x40 // version 4
	r[8] = r[8] & 0x3f | 0x80
	return fmt.tprintf("%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
		r[0], r[1], r[2], r[3], r[4], r[5], r[6], r[7], r[8], r[9], r[10], r[11], r[12], r[13], r[14], r[15])
}

// lv_guest_run runs a shell command in a VM through its guest agent and waits for it. ran is
// false if the agent could not be asked (it is not up yet, or is restarting): try again. err is
// set when the command took too long or the build was stopped. Keep the output small.
lv_guest_run :: proc(p: ^Provider, b: ^Build, id, command: string, timeout: time.Duration) -> (out: string, code: int, ran: bool, err: string) {
	return lv_guest_exec(p, b, id, {"/bin/sh", "-c", command}, timeout)
}

// lv_guest_exec runs a program in a VM, as lv_guest_run runs a shell command.
lv_guest_exec :: proc(p: ^Provider, b: ^Build, id: string, argv: []string, timeout: time.Duration) -> (out: string, code: int, ran: bool, err: string) {
	Exec :: struct {
		execute:   string,
		arguments: struct {
			path:           string,
			arg:            []string,
			capture_output: bool `json:"capture-output"`,
		},
	}
	request, merr := json.marshal(Exec{"guest-exec", {argv[0], argv[1:], true}}, allocator = context.temp_allocator)
	if merr != nil {
		return "", 0, true, "libvirt: marshal guest-exec"
	}
	Started :: struct {
		ret: struct {
			pid: i64,
		} `json:"return"`,
	}
	reply, serr := virsh(p, "qemu-agent-command", id, string(request), "--timeout", "10", timeout = 20)
	started: Started
	if serr != "" || json.unmarshal(transmute([]u8)reply, &started, allocator = context.temp_allocator) != nil || started.ret.pid == 0 {
		return "", 0, false, ""
	}
	Status :: struct {
		ret: struct {
			exited:   bool,
			exitcode: int,
			out_data: string `json:"out-data"`,
			err_data: string `json:"err-data"`,
		} `json:"return"`,
	}
	ask := fmt.tprintf("{{\"execute\":\"guest-exec-status\",\"arguments\":{{\"pid\":%d}}}}", started.ret.pid)
	deadline := time.time_add(time.now(), timeout)
	for {
		// As on Proxmox: what an unfinished command's answer took is given back at once.
		asking := runtime.default_temp_allocator_temp_begin()
		st: Status
		if reply, serr = virsh(p, "qemu-agent-command", id, ask, "--timeout", "10", timeout = 20); serr != "" || json.unmarshal(transmute([]u8)reply, &st, allocator = context.temp_allocator) != nil {
			// The agent restarts during a build, and takes what it knew of the command with it.
			return "", 0, false, ""
		}
		if st.ret.exited {
			o, _ := base64.decode(st.ret.out_data, allocator = context.temp_allocator)
			e, _ := base64.decode(st.ret.err_data, allocator = context.temp_allocator)
			out = strings.concatenate({string(o), string(e)}, context.temp_allocator)
			if len(out) > 4000 {
				out = out[len(out) - 4000:]
			}
			return out, st.ret.exitcode, true, ""
		}
		runtime.default_temp_allocator_temp_end(asking)
		if time.diff(time.now(), deadline) < 0 {
			return "", 0, true, "the command did not end in time"
		}
		if !build_wait(b, 2 * time.Second) {
			return "", 0, true, BUILD_STOPPED
		}
	}
}

// lv_pool_dir: the directory of the provider's storage pool.
@(private = "file")
lv_pool_dir :: proc(p: ^Provider) -> (dir: string, err: string) {
	pool := lv_of(p).storage_pool
	xml: string
	if xml, err = virsh(p, "pool-dumpxml", pool); err != "" {
		return
	}
	dir = xml_unescape(between(between(xml, "<target>", "</target>"), "<path>", "</path>"))
	if !strings.contains(xml, "<pool type='dir'>") || !strings.has_prefix(dir, "/") {
		return "", fmt.tprintf("libvirt: storage pool %s must be a directory (type dir) to build templates in", pool)
	}
	return strings.trim_right(dir, "/"), ""
}

// lv_scratch: where the cloud image is kept until it is on the host.
@(private = "file")
lv_scratch :: proc(lv: ^Libvirt) -> string {
	if lv.scratch != "" {
		return lv.scratch
	}
	if dir := os.get_env("TMPDIR", context.temp_allocator); dir != "" {
		return dir
	}
	return "/var/tmp" // not /tmp: that is often kept in memory
}

lv_build :: proc(p: ^Provider, b: ^Build) -> (id: string, err: string) {
	if b.def.base.windows {
		return lv_build_windows(p, b)
	}
	lv := lv_of(p)
	def := b.def
	pool := lv.storage_pool
	dir: string
	if dir, err = lv_pool_dir(p); err != "" {
		return
	}

	// The cloud image, here: the host has no way to fetch it that OrcJo could ask for.
	sum: string
	if sum, err = distro_checksum(def.base, lv.transport); err != "" {
		return "", fmt.tprintf("the checksum of the %s cloud image: %s", def.base.name, err)
	}
	image := fmt.tprintf("%s/orcjo-%s-%s.img", lv_scratch(lv), p.name, def.name)
	defer os.remove(image)
	build_log(b, "downloading the %s cloud image", def.base.name)
	size: i64
	if size, err = distro_download(def.base, sum, image, lv.transport, b); err != "" {
		return "", err if err == BUILD_STOPPED else fmt.tprintf("downloading the %s cloud image: %s", def.base.name, err)
	}

	now := time.now()
	name := lv_template_name(def.name, now)
	if !lv_valid_name(name) {
		return "", fmt.tprintf("libvirt: %q can't be a domain's name", name)
	}
	disk := lv_volume(name)
	seed_name := fmt.tprintf("orcjo-seed-%s.iso", def.name)
	year, month, day := time.date(now)
	domain := Lv_Build_Domain {
		name        = name,
		uuid        = random_uuid(),
		description = fmt.tprintf("OrcJo is building a template here, from %s.", def.base.name),
		tags        = build_tags(def.name),
		serial      = "build",
		disk        = fmt.tprintf("%s/%s", dir, disk),
		seed        = fmt.tprintf("%s/%s", dir, seed_name),
		system      = lv.mode == "system",
	}

	// The domain first: it has the build's tags, so whatever happens next, it is found and removed
	// with its disk. When the build gives up, the domain goes before the seed it has as a CD.
	build_machine(b, name)
	done, seeded := false, false
	defer if seeded {
		if _, derr := virsh(p, "vol-delete", seed_name, "--pool", pool, unless = "Storage volume not found"); derr != "" {
			build_log(b, "the seed image %s stays: %s", seed_name, derr)
		}
	}
	if _, err = virsh(p, "define", "/dev/stdin", stdin = lv_build_xml(domain)); err != "" {
		return
	}
	defer if !done {
		lv_stop(p, "", name)
		if derr := lv_destroy(p, "", name); derr != "" {
			build_log(b, "domain %s could not be removed: %s", name, derr)
		}
	}
	// Its disk: a volume of the image's format, filled with the image, then grown.
	if _, err = virsh(p, "vol-create-as", pool, disk, LV_BUILD_DISK, "--format", "qcow2"); err != "" {
		return
	}
	if at, perr := virsh(p, "vol-path", disk, "--pool", pool); perr != "" || strings.trim_space(at) != domain.disk {
		return "", fmt.tprintf("libvirt: storage pool %s put %s at %q, not in its directory %s", pool, disk, strings.trim_space(at), dir)
	}
	build_log(b, "uploading the image to the host (%d MB)", size / (1024 * 1024))
	if _, err = virsh(p, "vol-upload", disk, image, "--pool", pool, timeout = LV_UPLOAD_TIMEOUT); err != "" {
		return
	}
	os.remove(image)
	if build_stopped(b) {
		return "", BUILD_STOPPED
	}
	if _, err = virsh(p, "vol-resize", disk, LV_BUILD_DISK, "--pool", pool, timeout = 120); err != "" {
		return
	}

	// The build's cloud-config, as a NoCloud seed. No host name in it: on Fedora cloud-init can't
	// set one from a seed, and calls the whole run degraded.
	seed: []u8
	meta := fmt.tprintf("instance-id: orcjo-build-%s-%d\n", def.name, time.time_to_unix(now))
	if seed, err = iso_image("cidata", {{"user-data", BUILD_CLOUD_CONFIG}, {"meta-data", transmute([]u8)meta}}, now); err != "" {
		return
	}
	// One that a build left behind when OrcJo ended goes first.
	if _, err = virsh(p, "vol-delete", seed_name, "--pool", pool, unless = "Storage volume not found"); err != "" {
		return
	}
	seeded = true
	if _, err = virsh(p, "vol-create-as", pool, seed_name, fmt.tprint(len(seed)), "--format", "raw"); err != "" {
		return
	}
	if _, err = virsh(p, "vol-upload", seed_name, "/dev/stdin", "--pool", pool, stdin = string(seed), timeout = 120); err != "" {
		return
	}
	if err = lv_start(p, "", name); err != "" {
		return
	}
	build_log(b, "VM %s started; its cloud-config installs the packages", name)

	// Wait for the cloud-config's last step, not for the agent: the agent may be there before it
	// (and be restarted by it), and on Fedora it can't run or read much until then.
	run :: proc(p: ^Provider, b: ^Build, name, command: string) -> (out: string, code: int, ran: bool, err: string) {
		return lv_guest_run(p, b, name, command, 25 * time.Minute)
	}
	why :: proc(p: ^Provider, b: ^Build, name: string) {
		if out, _, ran, _ := run(p, b, name, GUEST_WHY); ran {
			build_output(b, out)
		}
	}
	started := time.now()
	for {
		_, code, ran, rerr := run(p, b, name, GUEST_READY)
		if rerr != "" {
			return "", rerr
		}
		if ran && code == 0 {
			break
		}
		if time.since(started) > 20 * time.Minute {
			why(p, b, name)
			return "", "the cloud-config did not finish in 20 minutes"
		}
		if !build_wait(b, 3 * time.Second) {
			return "", BUILD_STOPPED
		}
	}
	out: string
	code: int
	ran: bool
	if out, code, ran, err = run(p, b, name, GUEST_CLOUD_INIT); err != "" {
		return
	}
	build_output(b, out)
	// 2: done, with warnings from the distro's or the host's side of cloud-init. The check
	// below covers OrcJo's side.
	if !ran || (code != 0 && code != 2) {
		why(p, b, name)
		return "", fmt.tprintf("cloud-init failed (status %d)", code)
	}
	build_log(b, "the cloud-config has finished")
	if out, code, ran, err = run(p, b, name, GUEST_CHECK); err != "" {
		return
	}
	build_output(b, out)
	if !ran || code != 0 {
		why(p, b, name)
		return "", "the VM is not what a template must be: see the build's log"
	}
	if out, code, ran, err = run(p, b, name, GUEST_RESET); err != "" {
		return
	}
	build_output(b, out)
	if !ran || code != 0 {
		return "", fmt.tprintf("resetting cloud-init failed (status %d)", code)
	}
	if _, err = virsh(p, "shutdown", name); err != "" {
		return "", fmt.tprintf("shutting the VM down: %s", err)
	}
	asked := time.now()
	for {
		state, serr := virsh(p, "domstate", name)
		if serr == "" && strings.trim_space(state) == "shut off" {
			break
		}
		if time.since(asked) > 2 * time.Minute {
			return "", "the VM did not shut down in 2 minutes"
		}
		if !build_wait(b, 2 * time.Second) {
			return "", BUILD_STOPPED
		}
	}
	build_log(b, "checked, reset and shut down")
	if build_stopped(b) {
		return "", BUILD_STOPPED
	}

	// The template's definition takes the build's place (the same UUID): no seed, the serial
	// number that job VMs need. The tags that make pools use it come last, after the test.
	domain.description = fmt.tprintf("OrcJo %s template, built by OrcJo on %04d-%02d-%02d.", def.base.name, year, int(month), day)
	domain.serial = LV_TEMPLATE_SERIAL
	domain.seed = ""
	if _, err = virsh(p, "define", "/dev/stdin", stdin = lv_build_xml(domain)); err != "" {
		return "", fmt.tprintf("turning the VM into a template: %s", err)
	}
	if err = build_trial(p, b, name); err != "" {
		return
	}
	if err = build_tag(p, b, name, ""); err != "" {
		return
	}
	done = true
	return name, ""
}

// lv_disk_file: the file of a domain's first disk, as its definition has it (escaped), or "".
@(private = "file")
lv_disk_file :: proc(xml: string) -> string {
	in_disk := false
	text := xml
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		switch {
		case strings.has_prefix(l, "<disk "):
			in_disk = strings.contains(l, " device='disk'")
		case l == "</disk>":
			in_disk = false
		case in_disk && strings.has_prefix(l, "<source ") && strings.contains(l, " file='"):
			return between(l, " file='", "'")
		}
	}
	return ""
}

// lv_remove_template removes a template: its disk, then its definition. A template a script
// built has its disk in the storage pool too, if deploy/provider-host.sh set the host up.
lv_remove_template :: proc(p: ^Provider, node, id: string) -> (err: string) {
	xml: string
	if xml, err = virsh(p, "dumpxml", id, "--inactive", unless = "failed to get domain"); err != "" || xml == "" {
		return
	}
	m := lv_machine(xml, 0)
	switch {
	case !m.template:
		return fmt.tprintf("libvirt: %s is not a template", id)
	case strings.trim_space(first_or(virsh(p, "domstate", id))) != "shut off":
		return fmt.tprintf("libvirt: template %s is not shut off", id)
	}
	if file := xml_unescape(lv_disk_file(xml)); file != "" {
		pool := lv_of(p).storage_pool
		_, errors, code, rerr := virsh_run(p, {"vol-delete", file})
		if rerr == "" && code != 0 && strings.contains(errors, "Storage volume not found") {
			// libvirt learns of a file that something else put into the pool only when asked to look.
			if _, err = virsh(p, "pool-refresh", pool); err != "" {
				return
			}
			_, errors, code, rerr = virsh_run(p, {"vol-delete", file})
		}
		switch {
		case rerr != "":
			return rerr
		case code != 0 && strings.contains(errors, "Storage volume not found"):
			log.warnf("%s: template %s: its disk %s is in no storage pool, so it stays: remove it on the host", p.name, id, file)
		case code != 0:
			return fmt.tprintf("libvirt: virsh vol-delete: %s", truncate(errors, 300))
		}
	}
	_, err = virsh(p, "undefine", id, "--nvram", unless = "failed to get domain")
	return
}

@(private = "file")
first_or :: proc(out, err: string) -> string {
	return out if err == "" else ""
}

// ---- Windows ----

// lv_windows_xml writes the definition of a Windows VM that is being built (with its CDs), or of
// the template (without). The same machine as templates/windows/build-libvirt.sh makes, and as on
// Proxmox where it matters: q35, UEFI without Secure Boot, host CPU, virtio disk and network,
// standard VGA, the clock in UTC, Hyper-V enlightenments. No TPM: Windows Server needs none, and
// OrcJo's clones couldn't have one.
lv_windows_xml :: proc(d: Lv_Build_Domain, cds: []string) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "<domain type='kvm'>\n  <name>%s</name>\n  <uuid>%s</uuid>\n  <description>%s</description>\n", xml_escape(d.name), d.uuid, xml_escape(d.description))
	fmt.sbprintf(&b, "  <metadata><orcjo:tags xmlns:orcjo='%s'>%s</orcjo:tags></metadata>\n", LV_TAGS, xml_escape(d.tags))
	fmt.sbprintf(&b, "  <memory unit='MiB'>%d</memory>\n  <vcpu>%d</vcpu>\n", WIN_BUILD_MEMORY, WIN_BUILD_CORES)
	strings.write_string(&b, "  <os firmware='efi'>\n    <type arch='x86_64' machine='q35'>hvm</type>\n")
	strings.write_string(&b, "    <firmware><feature enabled='no' name='secure-boot'/><feature enabled='no' name='enrolled-keys'/></firmware>\n  </os>\n")
	strings.write_string(&b, "  <features>\n    <acpi/><apic/>\n    <hyperv mode='custom'>\n")
	strings.write_string(&b, "      <relaxed state='on'/><vapic state='on'/><spinlocks state='on' retries='8191'/><vpindex state='on'/>\n")
	strings.write_string(&b, "      <runtime state='on'/><synic state='on'/><stimer state='on'/><frequencies state='on'/>\n")
	strings.write_string(&b, "      <tlbflush state='on'/><ipi state='on'/>\n    </hyperv>\n  </features>\n")
	fmt.sbprintf(&b, "  <cpu mode='host-passthrough'><topology sockets='1' dies='1' clusters='1' cores='%d' threads='1'/></cpu>\n", WIN_BUILD_CORES)
	strings.write_string(&b, "  <clock offset='utc'>\n    <timer name='rtc' tickpolicy='catchup'/><timer name='pit' tickpolicy='delay'/>\n")
	strings.write_string(&b, "    <timer name='hpet' present='no'/><timer name='hypervclock' present='yes'/>\n  </clock>\n")
	strings.write_string(&b, "  <pm><suspend-to-mem enabled='no'/><suspend-to-disk enabled='no'/></pm>\n  <devices>\n")
	// The disk boots first: while it is empty, the firmware goes on to the Windows ISO, the first CD.
	fmt.sbprintf(&b, "    <disk type='file' device='disk'>\n      <driver name='qemu' type='qcow2' discard='unmap'/>\n      <source file='%s'/>\n      <target dev='vda' bus='virtio'/>\n      <boot order='1'/>\n    </disk>\n", xml_escape(d.disk))
	for cd, i in cds {
		fmt.sbprintf(&b, "    <disk type='file' device='cdrom'>\n      <driver name='qemu' type='raw'/>\n      <source file='%s'/>\n      <target dev='sd%c' bus='sata'/>\n      <readonly/>\n", xml_escape(cd), 'a' + rune(i))
		if i == 0 {
			strings.write_string(&b, "      <boot order='2'/>\n")
		}
		strings.write_string(&b, "    </disk>\n")
	}
	if d.system {
		strings.write_string(&b, "    <interface type='network'><source network='default'/><model type='virtio'/></interface>\n")
	} else {
		strings.write_string(&b, "    <interface type='user'><backend type='passt'/><model type='virtio'/></interface>\n")
	}
	strings.write_string(&b, "    <channel type='unix'><target type='virtio' name='org.qemu.guest_agent.0'/></channel>\n")
	strings.write_string(&b, "    <video><model type='vga'/></video>\n    <memballoon model='none'/>\n")
	strings.write_string(&b, "    <rng model='virtio'><backend model='random'>/dev/urandom</backend></rng>\n  </devices>\n</domain>\n")
	return strings.to_string(b)
}

// lv_iso_volume: the path of an ISO in the storage pool, or "" if libvirt has no such volume
// there, also after looking again: a file someone put into the directory is new to it.
@(private = "file")
lv_iso_volume :: proc(p: ^Provider, name: string) -> (path: string, err: string) {
	pool := lv_of(p).storage_pool
	for try in 0 ..< 2 {
		out, errors, code, rerr := virsh_run(p, {"vol-path", name, "--pool", pool})
		switch {
		case rerr != "":
			return "", rerr
		case code == 0:
			return strings.trim_space(out), ""
		case !strings.contains(errors, "Storage volume not found"):
			return "", fmt.tprintf("libvirt: virsh vol-path: %s", truncate(errors, 300))
		}
		if try == 0 {
			if _, err = virsh(p, "pool-refresh", pool); err != "" {
				return
			}
		}
	}
	return "", ""
}

// lv_build_windows builds a Windows template as templates/windows/build-libvirt.sh does, but
// through libvirt and the guest agent alone. The Windows ISO must be in the storage pool; the
// virtio-win ISO is fetched and put there if it is missing.
lv_build_windows :: proc(p: ^Provider, b: ^Build) -> (id: string, err: string) {
	lv := lv_of(p)
	def := b.def
	pool := lv.storage_pool
	dir: string
	if dir, err = lv_pool_dir(p); err != "" {
		return
	}
	windows, virtio: string
	if windows, err = lv_iso_volume(p, def.iso); err != "" {
		return
	}
	if windows == "" {
		return "", fmt.tprintf("the Windows ISO %s is not in storage pool %s (%s): put it there", def.iso, pool, dir)
	}
	if virtio, err = lv_iso_volume(p, VIRTIO_ISO); err != "" {
		return
	}
	if virtio == "" {
		file := fmt.tprintf("%s/orcjo-%s-virtio.iso", lv_scratch(lv), p.name)
		defer os.remove(file)
		build_log(b, "downloading the virtio-win drivers")
		size: i64
		if size, err = file_download(VIRTIO_URL, VIRTIO_SHA256, file, lv.transport, b); err != "" {
			return "", err if err == BUILD_STOPPED else fmt.tprintf("downloading the virtio-win drivers: %s", err)
		}
		build_log(b, "uploading them to the host (%d MB)", size / (1024 * 1024))
		if _, err = virsh(p, "vol-create-as", pool, VIRTIO_ISO, fmt.tprint(size), "--format", "raw"); err != "" {
			return
		}
		if _, err = virsh(p, "vol-upload", VIRTIO_ISO, file, "--pool", pool, timeout = LV_UPLOAD_TIMEOUT); err != "" {
			// Half a file under that name would pass for the drivers next time.
			virsh(p, "vol-delete", VIRTIO_ISO, "--pool", pool, unless = "Storage volume not found")
			return
		}
		virtio = fmt.tprintf("%s/%s", dir, VIRTIO_ISO)
	}
	if build_stopped(b) {
		return "", BUILD_STOPPED
	}

	now := time.now()
	name := lv_template_name(def.name, now)
	if !lv_valid_name(name) {
		return "", fmt.tprintf("libvirt: %q can't be a domain's name", name)
	}
	disk := lv_volume(name)
	unattend_name := fmt.tprintf("orcjo-unattend-%s.iso", def.name)
	unattend := fmt.tprintf("%s/%s", dir, unattend_name)
	year, month, day := time.date(now)
	domain := Lv_Build_Domain {
		name        = name,
		uuid        = random_uuid(),
		description = fmt.tprintf("OrcJo is building a template here, from %s.", def.base.name),
		tags        = build_tags(def.name),
		disk        = fmt.tprintf("%s/%s", dir, disk),
		system      = lv.mode == "system",
	}
	image: []u8
	if image, err = windows_unattend(def, windows_password(), now); err != "" {
		return
	}

	// As for Linux: the domain first, so that it is found whatever happens; and when the build
	// gives up, the domain goes before the image it has as a CD. That image holds the password, so
	// it goes as soon as Windows has copied what it needs.
	build_machine(b, name)
	done, have_unattend := false, false
	remove_unattend :: proc(p: ^Provider, b: ^Build, name: string, have: ^bool) {
		if have^ {
			if _, derr := virsh(p, "vol-delete", name, "--pool", lv_of(p).storage_pool, unless = "Storage volume not found"); derr != "" {
				build_log(b, "the answer file's image %s stays: %s", name, derr)
			} else {
				have^ = false
			}
		}
	}
	defer remove_unattend(p, b, unattend_name, &have_unattend)
	if _, err = virsh(p, "define", "/dev/stdin", stdin = lv_windows_xml(domain, {windows, virtio, unattend})); err != "" {
		return
	}
	defer if !done {
		lv_stop(p, "", name)
		if derr := lv_destroy(p, "", name); derr != "" {
			build_log(b, "domain %s could not be removed: %s", name, derr)
		}
	}
	if _, err = virsh(p, "vol-create-as", pool, disk, fmt.tprintf("%dG", WIN_BUILD_DISK), "--format", "qcow2"); err != "" {
		return
	}
	if at, perr := virsh(p, "vol-path", disk, "--pool", pool); perr != "" || strings.trim_space(at) != domain.disk {
		return "", fmt.tprintf("libvirt: storage pool %s put %s at %q, not in its directory %s", pool, disk, strings.trim_space(at), dir)
	}
	if _, err = virsh(p, "vol-delete", unattend_name, "--pool", pool, unless = "Storage volume not found"); err != "" {
		return
	}
	have_unattend = true
	if _, err = virsh(p, "vol-create-as", pool, unattend_name, fmt.tprint(len(image)), "--format", "raw"); err != "" {
		return
	}
	if _, err = virsh(p, "vol-upload", unattend_name, "/dev/stdin", "--pool", pool, stdin = string(image), timeout = 120); err != "" {
		return
	}
	if err = lv_start(p, "", name); err != "" {
		return
	}
	g := Win_Guest {
		b = b,
		p = p,
		id = name,
		exec = proc(g: ^Win_Guest, argv: []string, timeout: time.Duration) -> (out: string, code: int, ran: bool, err: string) {
			return lv_guest_exec(g.p, g.b, g.id, argv, timeout)
		},
		stopped = proc(g: ^Win_Guest) -> bool {
			state, serr := virsh(g.p, "domstate", g.id)
			return serr == "" && strings.trim_space(state) == "shut off"
		},
		press = proc(g: ^Win_Guest) -> string {
			_, err := virsh(g.p, "send-key", g.id, "KEY_ENTER")
			return err
		},
		written = proc(g: ^Win_Guest) -> (bytes: i64, ok: bool) {
			stats, serr := virsh(g.p, "domblkstat", g.id, "vda")
			if serr != "" {
				return
			}
			text := strings.trim_space(between(strings.concatenate({stats, "\n"}, context.temp_allocator), "wr_bytes ", "\n"))
			bytes, ok = strconv.parse_i64(text, 10)
			return
		},
		reset = proc(g: ^Win_Guest) -> string {
			_, err := virsh(g.p, "reset", g.id)
			return err
		},
	}
	if err = windows_boot_installer(&g); err != "" {
		return
	}
	build_log(b, "VM %s started; Windows installs itself (15 to 30 minutes)", name)
	if err = windows_wait_install(&g); err != "" {
		return
	}
	build_log(b, "Windows is installed")
	if _, eerr := virsh(p, "change-media", name, "sdc", "--eject", "--live", "--config"); eerr != "" {
		build_log(b, "the answer file's image stays in its drive: %s", eerr)
	}
	remove_unattend(p, b, unattend_name, &have_unattend)
	if err = windows_provision(&g); err != "" {
		return
	}
	if err = windows_generalize(&g); err != "" {
		return
	}

	// The template's definition takes the build's place: the same UUID, so the firmware's
	// variables stay, and no CDs. The tags that make pools use it come last, after the test.
	domain.description = fmt.tprintf("OrcJo %s template, built by OrcJo on %04d-%02d-%02d.", def.base.name, year, int(month), day)
	if _, err = virsh(p, "define", "/dev/stdin", stdin = lv_windows_xml(domain, nil)); err != "" {
		return "", fmt.tprintf("turning the VM into a template: %s", err)
	}
	if err = build_trial(p, b, name); err != "" {
		return
	}
	if err = build_tag(p, b, name, ""); err != "" {
		return
	}
	done = true
	return name, ""
}
