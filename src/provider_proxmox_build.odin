package orcjo

// Building a Linux template on Proxmox VE through its API, as templates/linux/build-proxmox.sh
// does over SSH: the node downloads the distro's cloud image, a VM is made from it and booted
// with the build's cloud-config, and when that has done its work the VM becomes a template.
//
// The API takes no cloud-init snippets, so the cloud-config goes in as a NoCloud seed: an ISO
// image (image_files.odin) uploaded to the provider's build_storage and attached as a CD. The
// cloud images go to the same storage, as import content.
//
// What the token needs for this, beyond what job VMs need, is in docs/providers.md.

import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

PVE_BUILD_NAME :: "orcjo-build-" // then the definition: the name of a VM that is being built

PVE_BUILD_MEMORY :: 4096 // MiB, as the job VMs get
PVE_BUILD_CORES :: 2
PVE_BUILD_DISK :: "20G"

// pve_plain: a value that goes into a VM's configuration as it is.
pve_plain :: proc(s: string) -> bool {
	for ch in s {
		switch ch {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '_', '.', ',', '=', ':', '-':
		case:
			return false
		}
	}
	return s != ""
}

pve_build_check :: proc(p: ^Provider, def: Definition) -> (err: string) {
	pp := pve_of(p)
	switch {
	case pp.build_storage == "":
		return fmt.tprintf("providers: [provider.%s] needs build_storage to build templates: a storage for ISO images and import content", p.name)
	case pp.template_ids == {}:
		return fmt.tprintf("providers: [provider.%s] needs template_ids to build templates: a range of VMIDs such as 9300-9399", p.name)
	case len(def.nodes) == 0:
		return fmt.tprintf("nodes is required for provider %s: the nodes that get a template", p.name)
	case !pve_plain(def.net):
		return fmt.tprintf("net: expected something like bridge=vmbr0,tag=2, got %q", def.net)
	case !pve_plain(def.storage) || strings.contains_any(def.storage, ",=:"):
		return fmt.tprintf("storage: not a storage's name: %q", def.storage)
	case !pve_plain(def.vga):
		return fmt.tprintf("vga: expected something like serial0 or virtio-gl, got %q", def.vga)
	}
	return ""
}

// pve_start_task calls an endpoint that starts a task, and returns the task's UPID ("" if the
// call was done at once).
@(private = "file")
pve_start_task :: proc(p: Pve, method, path: string, form: ..Kv) -> (upid: string, err: string) {
	body: []u8
	if body, err = pve_request(p, method, path, ..form); err != "" {
		return
	}
	return pve_upid(body), ""
}

@(private = "file")
pve_upid :: proc(body: []u8) -> string {
	v, jerr := json.parse(body, allocator = context.temp_allocator)
	if jerr == .None {
		if obj, ok := v.(json.Object); ok {
			if upid, is_str := obj["data"].(json.String); is_str {
				return string(upid)
			}
		}
	}
	return ""
}

// pve_build_wait waits for a task, and stops it if the build is stopped.
@(private = "file")
pve_build_wait :: proc(p: Pve, b: ^Build, node, upid: string, timeout: time.Duration) -> (err: string) {
	if upid == "" {
		return ""
	}
	deadline := time.time_add(time.now(), timeout)
	path := fmt.tprintf("nodes/%s/tasks/%s", node, url_escape_string(upid))
	for {
		st: Pve_Task_Status
		if err = pve_call(p, "GET", fmt.tprintf("%s/status", path), &st); err != "" {
			return
		}
		if st.status == "stopped" {
			return "" if st.exitstatus == "OK" else fmt.tprintf("PVE task failed: %s", st.exitstatus)
		}
		overdue := time.diff(time.now(), deadline) < 0
		if overdue || !build_wait(b, time.Second) {
			pve_call(p, "DELETE", path, cast(^int)nil)
			return fmt.tprintf("PVE task %s: timeout", upid) if overdue else BUILD_STOPPED
		}
	}
}

// pve_task runs a call that starts a task, and waits for it.
@(private = "file")
pve_task :: proc(p: Pve, b: ^Build, node, method, path: string, timeout: time.Duration, form: ..Kv) -> (err: string) {
	upid: string
	if upid, err = pve_start_task(p, method, path, ..form); err != "" {
		return
	}
	return pve_build_wait(p, b, node, upid, timeout)
}

// pve_upload puts a file on a storage, as an ISO image.
pve_upload :: proc(p: Pve, b: ^Build, node, storage, name: string, data: []u8) -> (err: string) {
	digest: [32]u8
	hash.hash_bytes_to_buffer(.SHA256, data, digest[:])
	sum, _ := hex.encode(digest[:], context.temp_allocator)
	BOUNDARY :: "orcjo-0f1e2d3c4b5a69788796a5b4c3d2e1f0"
	body := strings.builder_make(0, len(data) + 1024, context.temp_allocator)
	for kv in ([]Kv{{"content", "iso"}, {"checksum-algorithm", "sha256"}, {"checksum", string(sum)}}) {
		fmt.sbprintf(&body, "--%s\r\nContent-Disposition: form-data; name=\"%s\"\r\n\r\n%s\r\n", BOUNDARY, kv.key, kv.value)
	}
	// The file is the last part: the node reads the other values before it.
	fmt.sbprintf(&body, "--%s\r\nContent-Disposition: form-data; name=\"filename\"; filename=\"%s\"\r\nContent-Type: application/octet-stream\r\n\r\n", BOUNDARY, name)
	strings.write_bytes(&body, data)
	fmt.sbprintf(&body, "\r\n--%s--\r\n", BOUNDARY)
	resp: []u8
	if resp, err = pve_send(p, "POST", fmt.tprintf("nodes/%s/storage/%s/upload", node, storage), "", fmt.tprintf("multipart/form-data; boundary=%s", BOUNDARY), body.buf[:]); err != "" {
		return
	}
	return pve_build_wait(p, b, node, pve_upid(resp), 5 * time.Minute)
}

Pve_Volume :: struct {
	volid: string, // "storage:import/name.qcow2"
}

// pve_volume_delete removes a file OrcJo put on a storage.
pve_volume_delete :: proc(p: Pve, node, storage, volid: string) -> string {
	return pve_run(p, "DELETE", node, fmt.tprintf("nodes/%s/storage/%s/content/%s", node, storage, url_escape_string(volid)), 2 * time.Minute)
}

// pve_guest_run runs a shell command in a VM through its guest agent and returns what it wrote
// (the end of it) and its exit code. ran is false if the agent did not take the command: it is
// not up yet. Keep a command's output small: the agent never finishes one that writes megabytes.
pve_guest_run :: proc(p: Pve, b: ^Build, node: string, vmid: int, command: string, timeout: time.Duration) -> (out: string, code: int, ran: bool, err: string) {
	number :: proc(v: json.Value) -> (int, bool) {
		#partial switch n in v {
		case json.Integer: return int(n), true
		case json.Float: return int(n), true
		case json.Boolean: return int(n), true
		case json.String:
			i, ok := strconv.parse_int(string(n), 10)
			return i, ok
		}
		return 0, false
	}
	data :: proc(body: []u8) -> json.Object {
		v, jerr := json.parse(body, allocator = context.temp_allocator)
		if jerr == .None {
			if obj, ok := v.(json.Object); ok {
				if d, is_obj := obj["data"].(json.Object); is_obj {
					return d
				}
			}
		}
		return nil
	}
	base := fmt.tprintf("nodes/%s/qemu/%d/agent", node, vmid)
	body, serr := pve_request(p, "POST", fmt.tprintf("%s/exec", base), {"command", "/bin/sh"}, {"command", "-c"}, {"command", command})
	if serr != "" {
		return "", 0, false, ""
	}
	pid, has_pid := number(data(body)["pid"])
	if !has_pid {
		return "", 0, false, ""
	}
	deadline := time.time_add(time.now(), timeout)
	for {
		if body, err = pve_request(p, "GET", fmt.tprintf("%s/exec-status", base), {"pid", fmt.tprint(pid)}); err != "" {
			// The agent restarts during a build, and takes what it knew of the command with it.
			return "", 0, false, ""
		}
		st := data(body)
		if exited, _ := number(st["exited"]); exited != 0 {
			o, _ := st["out-data"].(json.String)
			e, _ := st["err-data"].(json.String)
			out = strings.concatenate({string(o), string(e)}, context.temp_allocator)
			if len(out) > 4000 {
				out = out[len(out) - 4000:]
			}
			code, _ = number(st["exitcode"])
			return out, code, true, ""
		}
		if time.diff(time.now(), deadline) < 0 {
			return "", 0, true, "the command did not end in time"
		}
		if !build_wait(b, 2 * time.Second) {
			return "", 0, true, BUILD_STOPPED
		}
	}
}

// pve_template_id chooses the VMID of a new template: the lowest free one in the provider's range.
@(private = "file")
pve_template_id :: proc(pp: ^Pve_Provider) -> (id: int, err: string) {
	vms: []Pve_Vm
	if vms, err = pve_vms(pp.api); err != "" {
		return
	}
	// The list only has what the token may see, so ask for each candidate too.
	outer: for v in pp.template_ids[0] ..= pp.template_ids[1] {
		for vm in vms {
			if vm.vmid == v {
				continue outer
			}
		}
		free: string
		if pve_call(pp.api, "GET", "cluster/nextid", &free, {"vmid", fmt.tprint(v)}) == "" {
			return v, ""
		}
	}
	return 0, fmt.tprintf("no VMID is free in template_ids (%d-%d)", pp.template_ids[0], pp.template_ids[1])
}

pve_build :: proc(p: ^Provider, b: ^Build) -> (id: string, err: string) {
	pp := pve_of(p)
	api := pp.api
	node, def := b.node, b.def
	store := pp.build_storage

	// The cloud image, on the node. Its name carries its checksum: the node keeps a file that
	// matches and refuses to replace one that doesn't.
	sum: string
	if sum, err = distro_checksum(def.base, api.transport); err != "" {
		return "", fmt.tprintf("the checksum of the %s cloud image: %s", def.base.name, err)
	}
	prefix := fmt.tprintf("%s:import/orcjo-%s-", store, def.base.name)
	image := fmt.tprintf("%s%s.qcow2", prefix, sum[:16])
	volumes: []Pve_Volume
	if err = pve_call(api, "GET", fmt.tprintf("nodes/%s/storage/%s/content", node, store), &volumes, {"content", "import"}); err != "" {
		return "", fmt.tprintf("listing storage %s: %s", store, err)
	}
	have := false
	for v in volumes {
		have |= v.volid == image
	}
	if !have {
		build_log(b, "downloading the %s cloud image", def.base.name)
		if err = pve_task(api, b, node, "POST", fmt.tprintf("nodes/%s/storage/%s/download-url", node, store), 30 * time.Minute,
			{"content", "import"}, {"filename", image[strings.index_byte(image, '/') + 1:]}, {"url", def.base.image}, {"checksum-algorithm", "sha256"}, {"checksum", sum}); err != "" {
			return "", fmt.tprintf("downloading %s: %s", def.base.image, err)
		}
		// The images before it are of no use any more.
		for v in volumes {
			if strings.has_prefix(v.volid, prefix) && strings.has_suffix(v.volid, ".qcow2") {
				if derr := pve_volume_delete(api, node, store, v.volid); derr != "" {
					build_log(b, "the old image %s stays: %s", v.volid, derr)
				}
			}
		}
	}
	if build_stopped(b) {
		return "", BUILD_STOPPED
	}

	// The build's cloud-config, as a NoCloud seed. No host name in it: on Fedora cloud-init can't
	// set one from a seed, and calls the whole run degraded.
	now := time.now()
	seed: []u8
	meta := fmt.tprintf("instance-id: orcjo-build-%s-%d\n", def.name, time.time_to_unix(now))
	if seed, err = iso_image("cidata", {{"user-data", BUILD_CLOUD_CONFIG}, {"meta-data", transmute([]u8)meta}}, now); err != "" {
		return
	}
	seed_name := fmt.tprintf("orcjo-seed-%s.iso", def.name)
	seed_volume := fmt.tprintf("%s:iso/%s", store, seed_name)
	if err = pve_upload(api, b, node, store, seed_name, seed); err != "" {
		return "", fmt.tprintf("uploading the seed image to storage %s: %s", store, err)
	}
	defer if derr := pve_volume_delete(api, node, store, seed_volume); derr != "" {
		build_log(b, "the seed image %s stays: %s", seed_volume, derr)
	}

	// The VM. Without tags at first: PVE checks tags against the VM itself before it is in the
	// pool, which a token with rights on the pool alone does not pass.
	vmid: int
	made := false
	done := false
	defer if made && !done {
		pve_stop(api, node, vmid)
		if derr := pve_destroy(api, node, vmid); derr != "" {
			build_log(b, "VM %d could not be removed: %s", vmid, derr)
		}
	}
	{
		build_lock(b)
		defer build_unlock(b)
		if vmid, err = pve_template_id(pp); err != "" {
			return
		}
		build_machine(b, fmt.tprint(vmid))
		upid: string
		if upid, err = pve_start_task(api, "POST", fmt.tprintf("nodes/%s/qemu", node),
			{"vmid", fmt.tprint(vmid)}, {"name", fmt.tprintf("%s%s", PVE_BUILD_NAME, def.name)}, {"pool", pp.pool}, {"ostype", "l26"},
			{"description", fmt.tprintf("OrcJo is building a template here, from %s.", def.base.name)},
			{"memory", fmt.tprint(PVE_BUILD_MEMORY)}, {"cores", fmt.tprint(PVE_BUILD_CORES)}, {"cpu", "host"}, {"agent", "enabled=1"},
			{"serial0", "socket"}, {"vga", def.vga}, {"net0", fmt.tprintf("virtio,%s", def.net)}, {"scsihw", "virtio-scsi-pci"},
			{"scsi0", fmt.tprintf("%s:0,import-from=%s,discard=on", def.storage, image)},
			{"ide2", fmt.tprintf("%s,media=cdrom", seed_volume)}, {"boot", "order=scsi0"}); err != "" {
			return "", fmt.tprintf("making the VM: %s", err)
		}
		made = true
		if err = pve_build_wait(api, b, node, upid, 15 * time.Minute); err != "" {
			return "", fmt.tprintf("making the VM: %s", err)
		}
	}
	if err = pve_set_config(api, node, vmid, {"tags", fmt.tprintf("orcjo;%s", build_tags(def.name))}); err != "" {
		return
	}
	if err = pve_call(api, "PUT", fmt.tprintf("nodes/%s/qemu/%d/resize", node, vmid), cast(^int)nil, {"disk", "scsi0"}, {"size", PVE_BUILD_DISK}); err != "" {
		return
	}
	if err = pve_task(api, b, node, "POST", fmt.tprintf("nodes/%s/qemu/%d/status/start", node, vmid), 2 * time.Minute); err != "" {
		return
	}
	build_log(b, "VM %d started; its cloud-config installs the packages", vmid)

	// Wait for the cloud-config's last step, not for the agent: the agent may be there before it
	// (and be restarted by it), and on Fedora it can't run or read much until then.
	run :: proc(api: Pve, b: ^Build, node: string, vmid: int, command: string) -> (out: string, code: int, ran: bool, err: string) {
		return pve_guest_run(api, b, node, vmid, command, 25 * time.Minute)
	}
	why :: proc(api: Pve, b: ^Build, node: string, vmid: int) {
		if out, _, ran, _ := run(api, b, node, vmid, GUEST_WHY); ran {
			build_output(b, out)
		}
	}
	started := time.now()
	for {
		_, code, ran, rerr := run(api, b, node, vmid, GUEST_READY)
		if rerr != "" {
			return "", rerr
		}
		if ran && code == 0 {
			break
		}
		if time.since(started) > 20 * time.Minute {
			why(api, b, node, vmid)
			return "", "the cloud-config did not finish in 20 minutes"
		}
		if !build_wait(b, 3 * time.Second) {
			return "", BUILD_STOPPED
		}
	}
	out: string
	code: int
	ran: bool
	if out, code, ran, err = run(api, b, node, vmid, GUEST_CLOUD_INIT); err != "" {
		return
	}
	build_output(b, out)
	// 2: done, with warnings from the distro's or the host's side of cloud-init. The check
	// below covers OrcJo's side.
	if !ran || (code != 0 && code != 2) {
		why(api, b, node, vmid)
		return "", fmt.tprintf("cloud-init failed (status %d)", code)
	}
	build_log(b, "the cloud-config has finished")
	if out, code, ran, err = run(api, b, node, vmid, GUEST_CHECK); err != "" {
		return
	}
	build_output(b, out)
	if !ran || code != 0 {
		why(api, b, node, vmid)
		return "", "the VM is not what a template must be: see the build's log"
	}
	if out, code, ran, err = run(api, b, node, vmid, GUEST_RESET); err != "" {
		return
	}
	build_output(b, out)
	if !ran || code != 0 {
		return "", fmt.tprintf("resetting cloud-init failed (status %d)", code)
	}
	if err = pve_task(api, b, node, "POST", fmt.tprintf("nodes/%s/qemu/%d/status/shutdown", node, vmid), 3 * time.Minute, {"timeout", "120"}); err != "" {
		return "", fmt.tprintf("shutting the VM down: %s", err)
	}
	build_log(b, "checked, reset and shut down")
	if build_stopped(b) {
		return "", BUILD_STOPPED
	}

	// PVE's own cloud-init drive takes the seed's place: it gives each clone its name and network.
	// ciupgrade=0: clones skip the package upgrade on first boot; the template was upgraded just now.
	config := fmt.tprintf("nodes/%s/qemu/%d/config", node, vmid)
	if err = pve_task(api, b, node, "PUT", config, time.Minute, {"delete", "ide2"}); err != "" {
		return
	}
	// The template's tags make pools use it, but only once it is a template. Until then the
	// build's tag stays, so that a VM left here by a crash is still found and removed.
	year, month, day := time.date(now)
	tags := fmt.tprintf("orcjo;template;%s", template_tags(def.name, time.time_to_unix(time.now())))
	if err = pve_task(api, b, node, "PUT", config, time.Minute,
		{"ide2", fmt.tprintf("%s:cloudinit", def.storage)}, {"ipconfig0", "ip=dhcp"}, {"ciupgrade", "0"}, {"name", fmt.tprintf("orcjo-%s", def.name)},
		{"description", fmt.tprintf("OrcJo %s template, built by OrcJo on %04d-%02d-%02d.", def.base.name, year, int(month), day)},
		{"tags", fmt.tprintf("%s;%s", tags, TAG_BUILD)}); err != "" {
		return
	}
	if err = pve_task(api, b, node, "POST", fmt.tprintf("nodes/%s/qemu/%d/template", node, vmid), 5 * time.Minute); err != "" {
		return "", fmt.tprintf("turning the VM into a template: %s", err)
	}
	done = true
	if terr := pve_set_config(api, node, vmid, {"tags", tags}); terr != "" {
		build_log(b, "the template keeps the tag %s: %s", TAG_BUILD, terr)
	}
	return fmt.tprint(vmid), ""
}
