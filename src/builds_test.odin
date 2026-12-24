package orcjo

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_rebuild_schedule :: proc(t: ^testing.T) {
	r, ok := parse_rebuild("")
	testing.expect(t, ok && r == {})
	testing.expect_value(t, rebuild_next(r, 1000, 0), 0)
	testing.expect_value(t, rebuild_text(r), "")

	r, ok = parse_rebuild("7d")
	testing.expect(t, ok && r.every == 7 * 86400)
	testing.expect_value(t, rebuild_next(r, 1000, 3600), 1000 + 7 * 86400)
	testing.expect_value(t, rebuild_text(r), "every 7 days")
	r, ok = parse_rebuild("12h")
	testing.expect(t, ok && r.every == 12 * 3600)
	testing.expect_value(t, rebuild_text(r), "every 12 hours")
	r, _ = parse_rebuild("1d")
	testing.expect_value(t, rebuild_text(r), "every day")

	// 1 January 1970 was a Thursday. Built on Thursday at 01:00: the next Sunday 03:00 is 3 days on.
	r, ok = parse_rebuild("Sun 03:00")
	testing.expect(t, ok && r.by_clock && r.day == 0 && r.minute == 180)
	testing.expect_value(t, rebuild_next(r, 3600, 0), 3 * 86400 + 3 * 3600)
	testing.expect_value(t, rebuild_text(r), "every Sunday at 03:00 by the server's clock")
	// Built on that Sunday at 03:00:05: a week later, not the same morning again.
	built: i64 = 3 * 86400 + 3 * 3600 + 5
	testing.expect_value(t, rebuild_next(r, built, 0), 10 * 86400 + 3 * 3600)
	// Built a moment before: that morning.
	testing.expect_value(t, rebuild_next(r, built - 10, 0), 3 * 86400 + 3 * 3600)
	// The server is 6 hours behind UTC: its Sunday 03:00 is 09:00 UTC.
	testing.expect_value(t, rebuild_next(r, 3600, -6 * 3600), 3 * 86400 + 9 * 3600)
	// Nothing built yet (0): long ago, so it is due.
	testing.expect(t, rebuild_next(r, 0, 0) < 7 * 86400)

	r, ok = parse_rebuild("4:30")
	testing.expect(t, ok && r.by_clock && r.day == -1 && r.minute == 270)
	testing.expect_value(t, rebuild_next(r, 3600, 0), 4 * 3600 + 1800)
	testing.expect_value(t, rebuild_next(r, 5 * 3600, 0), 86400 + 4 * 3600 + 1800)
	testing.expect_value(t, rebuild_text(r), "every day at 04:30 by the server's clock")

	for bad in ([]string{"7", "d", "0d", "-1d", "7w", "soon", "Sun", "Sun 3", "Sun 25:00", "Sun 03:60", "Sun 03:5", "Funday 03:00", "Sun Mon 03:00", "7d 03:00", "9999d"}) {
		_, ok = parse_rebuild(bad)
		testing.expectf(t, !ok, "%q was taken", bad)
	}
}

@(private = "file")
TEMPLATE_CONFIG :: `
[forgejo]
url = https://git.example.com/
token_env = FJ

[provider.pve]
type = proxmox
url = https://pve3.example.com:8006/
token_id_env = ID
token_secret_env = SECRET
%s

[provider.box]
type = podman
url = unix:///run/podman.sock

[pool.fedora]
provider = pve
labels = fedora
templates = @fedora-45

[pool.box]
provider = box
labels = box
templates = @fedora-45
repos = me/*
%s`

@(private = "file")
template_env :: proc(key: string) -> string {
	return "x"
}

@(test)
test_config_definitions :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	BUILD :: "build_storage = local\ntemplate_ids = 9300-9399"
	cfg, err := config_load(fmt.tprintf(TEMPLATE_CONFIG, BUILD, `
[template.ubuntu-2604]
base = ubuntu-26.04
providers = box

[template.fedora-45]
base = fedora-45
providers = pve, box
nodes = pve3, pve1
net = bridge=vmbr0,tag=20
rebuild = Sun 03:00
keep = 2
`), template_env)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(cfg.definitions), 2)
	def := cfg.definitions[0]
	testing.expect(t, def.name == "fedora-45" && def.base.name == "fedora-45" && def.keep == 2 && def.rebuild.by_clock && def.rebuild.day == 0)
	testing.expect(t, len(def.providers) == 2 && cfg.providers[def.providers[0]].name == "pve" && cfg.providers[def.providers[1]].name == "box")
	testing.expect(t, len(def.nodes) == 2 && def.nodes[1] == "pve1" && def.net == "bridge=vmbr0,tag=20" && def.storage == "local-zfs" && def.vga == "serial0")
	def = cfg.definitions[1]
	testing.expect(t, def.test) // unless it says otherwise
	testing.expect(t, def.name == "ubuntu-2604" && def.keep == 1 && def.rebuild == {} && len(def.nodes) == 0)
	pp := pve_of(&cfg.providers[def.providers[0] if cfg.providers[def.providers[0]].name == "pve" else 1 - def.providers[0]])
	testing.expect(t, pp.build_storage == "local" && pp.template_ids == {9300, 9399})

	bad :: proc(t: ^testing.T, provider, section, want: string, loc := #caller_location) {
		_, err := config_load(fmt.tprintf(TEMPLATE_CONFIG, provider, section), template_env)
		testing.expectf(t, strings.contains(err, want), "%q does not say %q", err, want, loc = loc)
	}
	bad(t, BUILD, "[template.Fedora]\nbase = fedora-45\nproviders = box", "template names may only use")
	bad(t, BUILD, "[template.f]\nbase = fedora-99\nproviders = box", "base must be one of: ")
	bad(t, BUILD, "[template.f]\nproviders = box", "base must be one of: ")
	bad(t, BUILD, "[template.f]\nbase = fedora-45", "providers is required")
	bad(t, BUILD, "[template.f]\nbase = fedora-45\nproviders = nowhere", "no [provider.nowhere]")
	bad(t, BUILD, "[template.f]\nbase = fedora-45\nproviders = box, box", "box is there twice")
	bad(t, BUILD, "[template.f]\nbase = fedora-45\nproviders = box\nrebuild = sometimes", "rebuild: expected")
	bad(t, BUILD, "[template.f]\nbase = fedora-45\nproviders = box\nkeep = 21", "keep must be 0 to 20")
	bad(t, BUILD, "[template.f]\nbase = fedora-45\nproviders = box\ntest = maybe", "test must be on or off")
	bad(t, BUILD, "[template.f]\nbase = fedora-45\nproviders = pve", "nodes is required for provider pve")
	bad(t, BUILD, "[template.f]\nbase = fedora-45\nproviders = pve\nnodes = pve3\nnet = bridge=vmbr0 --evil", "net: expected")
	bad(t, BUILD, "[template.f]\nbase = fedora-45\nproviders = pve\nnodes = pve3\nstorage = a:b", "storage: not a storage's name")
	bad(t, BUILD, "[template.f]\nbase = fedora-45\nproviders = pve\nnodes = pve3;x", "not a node's name")
	bad(t, "", "[template.f]\nbase = fedora-45\nproviders = pve\nnodes = pve3", "needs build_storage")
	bad(t, "build_storage = local", "[template.f]\nbase = fedora-45\nproviders = pve\nnodes = pve3", "needs template_ids")
	bad(t, "build_storage = local\ntemplate_ids = 9399-9300", "", "template_ids: expected a range")
	bad(t, "build_storage = lo cal", "", "build_storage: not a storage's name")
	// max_memory: too small for a build, or for a container (4 GiB each), is a mistake.
	cfg, err = config_load(fmt.tprintf(TEMPLATE_CONFIG, BUILD + "\nmax_memory = 48g ; on each node", ""), template_env)
	testing.expect(t, err == "" && cfg.providers[1].name == "pve" && cfg.providers[1].max_memory == 48 << 30 && cfg.providers[0].max_memory == 0, err)
	bad(t, BUILD + "\nmax_memory = 48 GB", "", "max_memory: expected a size")
	bad(t, BUILD + "\nmax_memory = 48", "", "max_memory: expected a size")
	bad(t, BUILD + "\nmax_memory = 3g", "[template.f]\nbase = fedora-45\nproviders = pve\nnodes = pve3", "a build needs 4 GiB of memory, more than the max_memory of pve")
	bad(t, "", "[provider.small]\ntype = podman\nurl = unix:///x\nmax_memory = 2g", "a single machine there has 4 GiB")
	// Without a definition the provider needs neither.
	_, err = config_load(fmt.tprintf(TEMPLATE_CONFIG, "", ""), template_env)
	testing.expect_value(t, err, "")
}

@(test)
test_distros :: proc(t: ^testing.T) {
	// As Ubuntu and Arch publish them.
	ubuntu := "8b30889c4dd7210ebb9a875fb57ea0a678064afcbeea2c73fc921352dacf8757 *noble-server-cloudimg-amd64.img\n1111111111111111111111111111111111111111111111111111111111111111 *noble-server-cloudimg-arm64.img\n"
	testing.expect_value(t, checksum_of(ubuntu, "noble-server-cloudimg-amd64.img"), "8b30889c4dd7210ebb9a875fb57ea0a678064afcbeea2c73fc921352dacf8757")
	testing.expect_value(t, checksum_of("3de1de012f79d1a1f7b06be245563f37074f02502361016419e3dcb35e64cb29  Arch-Linux-x86_64-cloudimg.qcow2\n", "Arch-Linux-x86_64-cloudimg.qcow2"), "3de1de012f79d1a1f7b06be245563f37074f02502361016419e3dcb35e64cb29")
	for bad in ([]string{"", "<html>not found</html>", "8b30 *noble-server-cloudimg-amd64.img", "ZZ30889c4dd7210ebb9a875fb57ea0a678064afcbeea2c73fc921352dacf8757 *noble-server-cloudimg-amd64.img", "8b30889c4dd7210ebb9a875fb57ea0a678064afcbeea2c73fc921352dacf8757 *other.img"}) {
		testing.expectf(t, checksum_of(bad, "noble-server-cloudimg-amd64.img") == "", "%q gave a checksum", bad)
	}
	// Every distro can be asked for, has an image with a checksum or a list of them, and a container
	// image. Windows has neither: an ISO that is on the provider, and the edition to install.
	for &d in distros {
		found, ok := distro_by_name(d.name)
		testing.expect(t, ok && found == &d, d.name)
		if d.windows {
			testing.expect(t, d.image == "" && d.container == "" && plain_file_name(d.iso) && d.edition != "", d.name)
			continue
		}
		testing.expect(t, strings.has_prefix(d.image, "https://") && d.container != "" && (len(d.sum) == 64) != (d.sums != "") && d.iso == "", d.name)
	}
	_, ok := distro_by_name("fedora-99")
	testing.expect(t, !ok)

	// A pinned checksum needs no request; a list is fetched, and one without the image is an error.
	transport :: proc(req: Http_Request) -> (Http_Response, string) {
		if strings.contains(req.url, "/noble/") {
			return {status = 200, sent = true, body = transmute([]u8)string("8b30889c4dd7210ebb9a875fb57ea0a678064afcbeea2c73fc921352dacf8757 *noble-server-cloudimg-amd64.img\n")}, ""
		}
		if strings.contains(req.url, "/resolute/") {
			return {status = 404, sent = true}, ""
		}
		return {status = 200, sent = true, body = transmute([]u8)string("nothing here\n")}, ""
	}
	d, _ := distro_by_name("fedora-45")
	sum, err := distro_checksum(d, nil)
	testing.expect(t, err == "" && len(sum) == 64)
	d, _ = distro_by_name("ubuntu-24.04")
	sum, err = distro_checksum(d, transport)
	testing.expect(t, err == "" && strings.has_prefix(sum, "8b30889c"), err)
	d, _ = distro_by_name("ubuntu-26.04")
	_, err = distro_checksum(d, transport)
	testing.expect(t, strings.contains(err, "HTTP 404"), err)
	d, _ = distro_by_name("arch")
	_, err = distro_checksum(d, transport)
	testing.expect(t, strings.contains(err, "has no SHA-256 for the image"), err)
}

@(test)
test_build_tags :: proc(t: ^testing.T) {
	testing.expect_value(t, build_tags("fedora-45"), "orcjo-build;d-fedora-45")
	testing.expect(t, has_build_tag("orcjo;orcjo-build;d-x") && has_build_tag(" orcjo-build ") && !has_build_tag("orcjo-builder;orcjo-template") && !has_build_tag(""))
	// A build's machine is no template and nobody's job machine.
	m := Machine{id = "1", tags = build_tags("x")}
	_, _, is_template := template_of(m)
	_, owned := parse_owned(m)
	testing.expect(t, !is_template && !owned)
	// A VM in OrcJo's pool that a build has made and not tagged yet is known by its name.
	vms := []Pve_Vm{{vmid = 9301, type = "qemu", name = "orcjo-build-fedora-45", pool = "orcjo", node = "pve3", status = "running"}, {vmid = 9302, type = "qemu", name = "orcjo-build-x", pool = "other", node = "pve3"}, {vmid = 9303, type = "qemu", name = "orcjo-build-y", pool = "orcjo", node = "pve3", template = 1}}
	ms := pve_machines(vms, "orcjo")
	testing.expect_value(t, len(ms), 3)
	testing.expect(t, ms[0].id == "9301" && has_build_tag(ms[0].tags) && !ms[0].template)
	testing.expect(t, ms[1].tags == "" && ms[2].tags == "")
	testing.expect_value(t, pve_machines(vms)[0].tags, "")
}

// ---- the Proxmox build, against an API that answers as PVE 9 does ----

@(private = "file")
Pve_Fake :: struct {
	calls:      [dynamic]string, // "METHOD path form"
	check_code: int, // what the template check exits with
	have_image: bool,
	no_clone:   bool, // the template can't be cloned
	no_net_right: bool, // the token may not change network cards
}

@(private = "file", thread_local)
pve_fake: Pve_Fake

@(private = "file")
pve_fake_transport :: proc(req: Http_Request) -> (Http_Response, string) {
	reply :: proc(body: string) -> (Http_Response, string) {
		return {status = 200, sent = true, body = transmute([]u8)body}, ""
	}
	_, _, path := strings.partition(req.url, "/api2/json/")
	body := string(req.body)
	if strings.contains(path, "/upload") {
		testing_ok := strings.contains(body, `name="content"`) && strings.contains(body, "\r\n\r\niso\r\n") && strings.contains(body, `name="filename"; filename="orcjo-seed-fedora-45.iso"`) && strings.contains(body, "CD001") && strings.contains(body, "#cloud-config")
		body = "multipart ok" if testing_ok else "multipart BAD"
	}
	path, _ = strings.replace_all(path, "%3A", ":", context.temp_allocator)
	path, _ = strings.replace_all(path, "%2F", "/", context.temp_allocator)
	append(&pve_fake.calls, fmt.aprintf("%s %s %s", req.method, path, body, allocator = runtime.heap_allocator()))
	switch {
	case strings.has_suffix(path, "/content?content=import"):
		if pve_fake.have_image {
			return reply(`{"data":[{"volid":"local:import/orcjo-fedora-45-50bdc5e70f6a24f5.qcow2"}]}`)
		}
		return reply(`{"data":[{"volid":"local:import/orcjo-fedora-45-0000000000000000.qcow2"},{"volid":"local:import/orcjo-arch-1111111111111111.qcow2"},{"volid":"local:import/mine.qcow2"}]}`)
	case strings.contains(path, "/tasks/") && !strings.contains(path, "nodes/pve3/tasks/UPID:pve3:") && !strings.contains(path, "nodes/pve1/tasks/UPID:pve1:"):
		return {status = 400, sent = true, body = transmute([]u8)string(`{"errors":{"upid":"no such task"}}`)}, "" // another node's
	case strings.contains(path, "/tasks/"):
		return reply(`{"data":{"status":"stopped","exitstatus":"OK"}}`)
	case strings.has_prefix(path, "cluster/resources"):
		return reply(`{"data":[{"vmid":9300,"name":"orcjo-fedora-45","node":"pve3","status":"stopped","template":1,"pool":"orcjo","tags":"orcjo"},{"vmid":105,"name":"other","node":"pve3","status":"running"}]}`)
	case strings.has_prefix(path, "cluster/nextid"):
		// 9301 belongs to someone else, which the list does not show.
		if strings.contains(path, "vmid=9301") {
			return {status = 400, sent = true, body = transmute([]u8)string(`{"errors":{"vmid":"VM 9301 already exists"}}`)}, ""
		}
		return reply(`{"data":"9302"}` if strings.contains(path, "vmid=") else `{"data":"101"}`)
	case strings.has_suffix(path, "/clone") && pve_fake.no_clone:
		return {status = 500, sent = true, body = transmute([]u8)string(`{"message":"no such base"}`)}, ""
	case req.method == "GET" && strings.has_suffix(path, "/101/config"):
		return reply(`{"data":{"net0":"virtio=AA:AA:AA:AA:AA:AA,bridge=vmbr0,tag=20","cores":2,"name":"orcjo-fedora-45-101"}}`)
	case req.method == "PUT" && strings.contains(body, "net0=") && pve_fake.no_net_right:
		return {status = 403, sent = true, body = transmute([]u8)string(`{"message":"Permission check failed (/vms/101, VM.Config.Network)"}`)}, ""
	case strings.has_suffix(path, "/101/status/current"):
		return reply(`{"data":{"status":"running","uptime":9}}`)
	case strings.has_suffix(path, "/agent/exec"):
		pid := 1
		switch {
		case strings.contains(path, "/101/"): pid = 6 // the test machine's log
		case strings.contains(body, "orcjo-bootstrap"): pid = 4 // the check
		case strings.contains(body, "template-ready"): pid = 2
		case strings.contains(body, "cloud-init%20status"): pid = 3
		case strings.contains(body, "cloud-init%20clean"): pid = 5
		}
		return reply(fmt.tprintf(`{{"data":{{"pid":%d}}}}`, pid))
	case strings.contains(path, "/agent/exec-status"):
		switch {
		case strings.contains(path, "pid=6"): return reply(`{"data":{"exited":1,"exitcode":0,"out-data":"# orcjo-bootstrap\nwaiting for a job\n"}}`)
		case strings.contains(path, "pid=3"): return reply(`{"data":{"exited":1,"exitcode":2,"out-data":"status: done\nextended_status: degraded done\n"}}`)
		case strings.contains(path, "pid=4"): return reply(fmt.tprintf(`{{"data":{{"exited":1,"exitcode":%d,"out-data":"checked\n"}}}}`, pve_fake.check_code))
		case strings.contains(path, "pid=1"): return reply(`{"data":{"exited":1,"exitcode":0,"out-data":"why it failed\n"}}`)
		}
		return reply(`{"data":{"exited":1,"exitcode":0}}`)
	case req.method == "PUT" && strings.has_suffix(path, "/resize"), strings.contains(body, "tags="):
		return reply(`{"data":null}`)
	}
	if strings.contains(path, "/upload") {
		return reply(`{"data":"UPID:pve1:0001:imgcopy"}`) // of the node that took the file
	}
	return reply(`{"data":"UPID:pve3:0001:task"}`)
}

@(private = "file")
pve_fake_provider :: proc() -> Provider {
	pp := new(Pve_Provider, context.temp_allocator)
	pp.api = pve_make({"https://pve3:8006"}, "id", "s", nil, context.temp_allocator)
	pp.api.transport = pve_fake_transport
	pp.pool, pp.build_storage, pp.template_ids = "orcjo", "local", {9300, 9310}
	pve_fake = {calls = make([dynamic]string, runtime.heap_allocator())} // a build frees temporary memory as it goes
	return Provider{name = "pve", type = &proxmox_provider, data = pp}
}

@(private = "file")
pve_fake_build :: proc() -> Build {
	base, _ := distro_by_name("fedora-45")
	return Build{def = Definition{name = "fedora-45", base = base, net = "bridge=vmbr0,tag=20", storage = "local-zfs", vga = "serial0"}, node = "pve3", lines = make([dynamic]string, context.temp_allocator)}
}

// index_of finds the first call that starts with want, from `from` on.
@(private = "file")
call_at :: proc(calls: []string, want: string, from := 0) -> int {
	for c, i in calls[from:] {
		if strings.has_prefix(c, want) {
			return from + i
		}
	}
	return -1
}

@(test)
test_pve_build :: proc(t: ^testing.T) {
	p := pve_fake_provider()
	b := pve_fake_build()
	id, err := pve_build(&p, &b)
	testing.expect_value(t, err, "")
	testing.expect_value(t, id, "9302")
	calls := pve_fake.calls[:]
	all := strings.join(calls, "\n", context.temp_allocator)
	expect_call :: proc(t: ^testing.T, calls: []string, want: string, from := 0, loc := #caller_location) -> int {
		at := call_at(calls, want, from)
		testing.expectf(t, at >= 0, "no call %q after call %d in:\n%s", want, from, strings.join(calls, "\n", context.temp_allocator), loc = loc)
		return max(at, 0)
	}
	contains :: proc(t: ^testing.T, call, want: string, loc := #caller_location) {
		testing.expectf(t, strings.contains(call, want), "%q is not in %q", want, call, loc = loc)
	}

	// The image: downloaded with its checksum in its name, and the one before it removed. Others stay.
	at := expect_call(t, calls, "POST nodes/pve3/storage/local/download-url ")
	contains(t, calls[at], "content=import&filename=orcjo-fedora-45-50bdc5e70f6a24f5.qcow2&url=https%3A%2F%2F")
	contains(t, calls[at], "&checksum-algorithm=sha256&checksum=50bdc5e70f6a24f5")
	at = expect_call(t, calls, "DELETE nodes/pve3/storage/local/content/local:import/orcjo-fedora-45-0000000000000000.qcow2", at)
	testing.expect(t, !strings.contains(all, "DELETE nodes/pve3/storage/local/content/local:import/orcjo-arch") && !strings.contains(all, "content/local:import/mine"))
	// The seed.
	at = expect_call(t, calls, "POST nodes/pve3/storage/local/upload multipart ok", at)
	// The VM: a free id from the range, no tags in the call that makes it.
	at = expect_call(t, calls, "POST nodes/pve3/qemu vmid=9302&name=orcjo-build-fedora-45&pool=orcjo&ostype=l26&", at)
	contains(t, calls[at], "&memory=4096&cores=2&cpu=host&agent=enabled%3D1&serial0=socket&vga=serial0&net0=virtio%2Cbridge%3Dvmbr0%2Ctag%3D20&scsihw=virtio-scsi-pci")
	contains(t, calls[at], "&scsi0=local-zfs%3A0%2Cimport-from%3Dlocal%3Aimport%2Forcjo-fedora-45-50bdc5e70f6a24f5.qcow2%2Cdiscard%3Don&ide2=local%3Aiso%2Forcjo-seed-fedora-45.iso%2Cmedia%3Dcdrom&boot=order%3Dscsi0")
	testing.expect(t, !strings.contains(calls[at], "tags"))
	at = expect_call(t, calls, "PUT nodes/pve3/qemu/9302/config tags=orcjo%3Borcjo-build%3Bd-fedora-45", at)
	at = expect_call(t, calls, "PUT nodes/pve3/qemu/9302/resize disk=scsi0&size=20G", at)
	at = expect_call(t, calls, "POST nodes/pve3/qemu/9302/status/start", at)
	// In the guest: ready, cloud-init's status, the check, the reset.
	at = expect_call(t, calls, "POST nodes/pve3/qemu/9302/agent/exec command=%2Fbin%2Fsh&command=-c&command=test%20-f%20%2Fetc%2Forcjo%2Ftemplate-ready", at)
	at = expect_call(t, calls, "GET nodes/pve3/qemu/9302/agent/exec-status?pid=3", at)
	at = expect_call(t, calls, "GET nodes/pve3/qemu/9302/agent/exec-status?pid=4", at)
	at = expect_call(t, calls, "GET nodes/pve3/qemu/9302/agent/exec-status?pid=5", at)
	at = expect_call(t, calls, "POST nodes/pve3/qemu/9302/status/shutdown timeout=120", at)
	// The seed's drive goes, PVE's own comes; the build's tags stay until the very end.
	at = expect_call(t, calls, "PUT nodes/pve3/qemu/9302/config delete=ide2", at)
	at = expect_call(t, calls, "PUT nodes/pve3/qemu/9302/config ide2=local-zfs%3Acloudinit&ipconfig0=ip%3Ddhcp&ciupgrade=0&name=orcjo-fedora-45&description=", at)
	contains(t, calls[at], "&tags=orcjo%3Btemplate%3Borcjo-build%3Bd-fedora-45")
	testing.expect(t, !strings.contains(calls[at], "orcjo-template"))
	at = expect_call(t, calls, "POST nodes/pve3/qemu/9302/template", at)
	at = expect_call(t, calls, "PUT nodes/pve3/qemu/9302/config tags=orcjo%3Btemplate%3Borcjo-template%3Bd-fedora-45%3Bb-", at)
	testing.expect(t, !strings.contains(calls[at], "orcjo-build"))
	// The seed is removed; the template is not.
	expect_call(t, calls, "DELETE nodes/pve3/storage/local/content/local:iso/orcjo-seed-fedora-45.iso", at)
	testing.expect(t, !strings.contains(all, "DELETE nodes/pve3/qemu/9302"))
	log := strings.join(b.lines[:], "\n", context.temp_allocator)
	for want in ([]string{"downloading the fedora-45 cloud image", "VM 9302 started; its cloud-config installs the packages", "extended_status: degraded done", "checked", "checked, reset and shut down"}) {
		contains(t, log, want)
	}

	// The image is there already: no download, and nothing removed from the storage but the seed.
	p = pve_fake_provider()
	pve_fake.have_image = true
	b = pve_fake_build()
	id, err = pve_build(&p, &b)
	testing.expect(t, err == "" && id == "9302", err)
	all = strings.join(pve_fake.calls[:], "\n", context.temp_allocator)
	testing.expect(t, !strings.contains(all, "download-url") && !strings.contains(all, "content/local:import"))

	// With the test: a clone with the build's tags, which waits for a job, and goes before the template
	// gets its tags.
	p = pve_fake_provider()
	b = pve_fake_build()
	b.def.test = true
	id, err = pve_build(&p, &b)
	testing.expect(t, err == "" && id == "9302", err)
	calls = pve_fake.calls[:]
	at = expect_call(t, calls, "POST nodes/pve3/qemu/9302/template")
	at = expect_call(t, calls, "POST nodes/pve3/qemu/9302/clone newid=101&name=orcjo-fedora-45-101&full=0&pool=orcjo", at)
	at = expect_call(t, calls, "PUT nodes/pve3/qemu/101/config tags=orcjo-build%3Bd-fedora-45", at)
	// It gets the MAC address that goes with its VMID, before it starts.
	mac, _ := strings.replace_all(pve_mac("pve3:8006", 101, 0), ":", "%3A", context.temp_allocator)
	at = expect_call(t, calls, fmt.tprintf("PUT nodes/pve3/qemu/101/config net0=virtio%%3D%s%%2Cbridge%%3Dvmbr0%%2Ctag%%3D20", mac), at)
	at = expect_call(t, calls, "POST nodes/pve3/qemu/101/status/start", at)
	at = expect_call(t, calls, "POST nodes/pve3/qemu/101/agent/exec", at)
	at = expect_call(t, calls, "POST nodes/pve3/qemu/101/status/stop", at)
	at = expect_call(t, calls, "DELETE nodes/pve3/qemu/101?", at)
	expect_call(t, calls, "PUT nodes/pve3/qemu/9302/config tags=orcjo%3Btemplate%3Borcjo-template%3B", at)

	// The template is no good: it goes, and never had a template's tags.
	p = pve_fake_provider()
	pve_fake.no_clone = true
	b = pve_fake_build()
	b.def.test = true
	id, err = pve_build(&p, &b)
	testing.expect(t, id == "" && strings.contains(err, "testing the template: making a machine from it: "), err)
	calls = pve_fake.calls[:]
	at = expect_call(t, calls, "POST nodes/pve3/qemu/9302/clone")
	expect_call(t, calls, "DELETE nodes/pve3/qemu/9302?", at)
	testing.expect(t, !strings.contains(strings.join(calls, "\n", context.temp_allocator), "orcjo-template"))
}

// A token that may not change the MAC address still gets its clones.
@(test)
test_pve_create_without_network_right :: proc(t: ^testing.T) {
	p := pve_fake_provider()
	pve_fake.no_net_right = true
	level := context.logger.lowest_level
	context.logger.lowest_level = .Fatal
	err := pve_create(&p, {template = {node = "pve3", id = "9300"}, id = "101", pool = "lin", tags = "orcjo-job"})
	context.logger.lowest_level = level
	testing.expect_value(t, err, "")
	testing.expect(t, pve_of(&p).macs_failed)
	testing.expect(t, call_at(pve_fake.calls[:], "PUT nodes/pve3/qemu/101/config net0=") > 0 && call_at(pve_fake.calls[:], "DELETE") < 0)
}

@(test)
test_pve_build_fails :: proc(t: ^testing.T) {
	// The VM is not what a template must be: it is removed, with the seed, and the log says why.
	p := pve_fake_provider()
	pve_fake.check_code = 1
	b := pve_fake_build()
	id, err := pve_build(&p, &b)
	testing.expect_value(t, id, "")
	testing.expect(t, strings.contains(err, "not what a template must be"), err)
	calls := pve_fake.calls[:]
	all := strings.join(calls, "\n", context.temp_allocator)
	stop := call_at(calls, "POST nodes/pve3/qemu/9302/status/stop")
	destroy := call_at(calls, "DELETE nodes/pve3/qemu/9302?purge=1")
	seed := call_at(calls, "DELETE nodes/pve3/storage/local/content/local:iso/orcjo-seed-fedora-45.iso")
	testing.expect(t, stop >= 0 && destroy > stop && seed > destroy, all)
	testing.expect(t, !strings.contains(all, "/template") && !strings.contains(all, "orcjo-template"), all)
	testing.expect(t, strings.contains(strings.join(b.lines[:], "\n", context.temp_allocator), "why it failed"))

	// Stopped before it starts: nothing is made.
	p = pve_fake_provider()
	pve_fake.have_image = true
	b = pve_fake_build()
	b.stop = true
	_, err = pve_build(&p, &b)
	testing.expect_value(t, err, BUILD_STOPPED)
	all = strings.join(pve_fake.calls[:], "\n", context.temp_allocator)
	testing.expect(t, !strings.contains(all, "POST nodes/pve3/qemu") && !strings.contains(all, "upload"), all)

	// No free id: nothing is made either, and the seed goes.
	p = pve_fake_provider()
	pve_of(&p).template_ids = {9300, 9301}
	b = pve_fake_build()
	_, err = pve_build(&p, &b)
	testing.expect(t, strings.contains(err, "no VMID is free in template_ids (9300-9301)"), err)
	all = strings.join(pve_fake.calls[:], "\n", context.temp_allocator)
	testing.expect(t, !strings.contains(all, "POST nodes/pve3/qemu ") && strings.contains(all, "DELETE nodes/pve3/storage/local/content/local:iso/orcjo-seed-fedora-45.iso"), all)
}

// ---- the Podman build ----

@(private = "file", thread_local)
pod_build_seen: [dynamic]Http_Request
@(private = "file", thread_local)
pod_build_answer: string
@(private = "file", thread_local)
pod_build_images: string

@(private = "file", thread_local)
pod_build_keeps: string // a name that can't be removed

@(private = "file")
pod_build_fake :: proc(req: Http_Request) -> (Http_Response, string) {
	append(&pod_build_seen, req)
	if req.method == "DELETE" && pod_build_keeps != "" && strings.has_suffix(req.url, pod_build_keeps) {
		return {status = 500, sent = true, body = transmute([]u8)string(`{"message":"it is in use"}`)}, ""
	}
	if strings.contains(req.url, "/libpod/build?") {
		// As Podman sends it: in pieces that end anywhere.
		if req.stream != nil {
			half := len(pod_build_answer) / 2
			req.stream(transmute([]u8)pod_build_answer[:half], req.user)
			req.stream(transmute([]u8)pod_build_answer[half:], req.user)
			return {status = 200, sent = true}, ""
		}
		return {status = 200, sent = true, body = transmute([]u8)pod_build_answer}, ""
	}
	if strings.contains(req.url, "/tag?") {
		return {status = 201, sent = true}, ""
	}
	return {status = 200, sent = true, body = transmute([]u8)pod_build_images}, ""
}

@(test)
test_podman_build :: proc(t: ^testing.T) {
	pod := new(Podman, context.temp_allocator)
	pod^ = Podman{socket = {local = "/run/p.sock"}, transport = pod_build_fake}
	p := Provider{name = "box", type = &podman_provider, data = pod}
	base, _ := distro_by_name("fedora-45")
	b := Build{def = Definition{name = "fedora-45", base = base}, lines = make([dynamic]string, context.temp_allocator)}
	pod_build_seen = make([dynamic]Http_Request, context.temp_allocator)
	name := pod_image_name("fedora-45", time.now())
	testing.expect(t, strings.has_prefix(name, "localhost/orcjo-runner:fedora-45-20") && len(name) == len("localhost/orcjo-runner:fedora-45-20261218-213000"), name)

	// The answer names no image id that could be trusted: the list of images is what counts.
	pod_build_answer = "{\"stream\":\"STEP 1/9: FROM registry.fedoraproject.org/fedora:45\\n\"}\n{\"stream\":\"COMMIT\\n\"}\n{\"stream\":\"abc123\\n\"}\n"
	images :: proc(name: string) -> string {
		return strings.concatenate({`[{"Id":"abc123","RepoTags":["`, name, `.untested"],"Labels":{"orcjo.tags":"orcjo-template;d-fedora-45;b-1797465793"}}]`}, context.temp_allocator)
	}
	// Whatever second the build takes for its name, the fake has that image.
	pod_build_images = images(pod_image_name("fedora-45", time.now()))
	id, err := pod_build(&p, &b)
	if err != "" { // the second changed in between
		pod_build_images = images(pod_image_name("fedora-45", time.now()))
		clear(&pod_build_seen)
		id, err = pod_build(&p, &b)
	}
	testing.expect_value(t, err, "")
	testing.expect(t, strings.has_prefix(id, "localhost/orcjo-runner:fedora-45-20"), id)
	// The list for what a crash left, the build, the list of what it made; then the name that makes
	// pools use it, and the other one goes.
	req := pod_build_seen[0]
	for seen in pod_build_seen {
		if strings.contains(seen.url, "/build?") {
			req = seen
		}
	}
	n := len(pod_build_seen)
	testing.expect(t, strings.has_suffix(pod_build_seen[n - 2].url, fmt.tprintf("/images/%s.untested/tag?repo=localhost%%2Forcjo-runner&tag=%s", id, id[len("localhost/orcjo-runner:"):])), pod_build_seen[n - 2].url)
	testing.expect(t, pod_build_seen[n - 1].method == "DELETE" && strings.has_suffix(pod_build_seen[n - 1].url, fmt.tprintf("/images/%s.untested", id)), pod_build_seen[n - 1].url)
	testing.expect(t, req.method == "POST" && req.unix_socket == "/run/p.sock" && req.timeout == POD_BUILD_TIMEOUT && req.stream != nil && req.abort != nil)
	for want in ([]string{"/libpod/build?dockerfile=Containerfile&t=localhost%2Forcjo-runner%3Afedora-45-20", "&nocache=true&pullpolicy=newer&", "&buildargs=%7B%22BASE%22%3A%22registry.fedoraproject.org%2Ffedora%3A45%22%7D", "&labels=%7B%22orcjo.tags%22%3A%22orcjo-template%3Bd-fedora-45%3Bb-"}) {
		testing.expectf(t, strings.contains(req.url, want), "%q is not in %q", want, req.url)
	}
	testing.expect_value(t, req.headers[0], "Content-Type: application/x-tar")
	// The context: the two files, as a tar archive.
	testing.expect(t, strings.has_prefix(string(req.body), "Containerfile\x00") && string(req.body[257:262]) == "ustar" && strings.contains(string(req.body), "orcjo-bootstrap\x00") && strings.contains(string(req.body), "ARG BASE"))
	log := strings.join(b.lines[:], "", context.temp_allocator)
	testing.expect(t, strings.contains(log, "STEP 1/9: FROM registry.fedoraproject.org/fedora:45\n") && strings.contains(log, "COMMIT\n"), log)

	// Podman says why a build failed, as a line of the answer.
	pod_build_answer = "{\"stream\":\"STEP 2/9: RUN false\\n\"}\n{\"errorDetail\":{\"message\":\"building at STEP \\\"RUN false\\\": exit status 1\"},\"error\":\"building at STEP \\\"RUN false\\\": exit status 1\"}\n"
	_, err = pod_build(&p, &b)
	testing.expect(t, strings.contains(err, `podman build: building at STEP "RUN false": exit status 1`), err)

	// It says nothing, and there is no image: that is no template.
	pod_build_answer = "{\"stream\":\"COMMIT\\n\"}\n"
	pod_build_images = "[]"
	_, err = pod_build(&p, &b)
	testing.expect(t, strings.contains(err, "there is no image"), err)

	// Stopped.
	b.stop = true
	_, err = pod_build(&p, &b)
	testing.expect_value(t, err, BUILD_STOPPED)

	// One that a crash left untested goes before the next build.
	b.stop = false
	clear(&pod_build_seen)
	pod_build_images = images("localhost/orcjo-runner:fedora-45-20261218-213000")
	_, _ = pod_build(&p, &b)
	testing.expect(t, pod_build_seen[1].method == "DELETE" && strings.has_suffix(pod_build_seen[1].url, ":fedora-45-20261218-213000.untested"), pod_build_seen[1].url)

	// Of any definition, and a marker whose image has lost its name. One that marks something stays.
	clear(&pod_build_seen)
	pod_build_images = `[{"Id":"a","RepoTags":["h/i:other.untested"],"Labels":{"orcjo.tags":"orcjo-template;d-gone;b-1"}},{"Id":"b","RepoTags":["h/i:b.rejected"],"Labels":{"orcjo.tags":"orcjo-template;d-x;b-1"}},{"Id":"c","RepoTags":["h/i:c","h/i:c.rejected"],"Labels":{"orcjo.tags":"orcjo-template;d-x;b-1"}}]`
	_, _ = pod_build(&p, &b)
	testing.expect(t, pod_build_seen[1].method == "DELETE" && strings.has_suffix(pod_build_seen[1].url, "/images/h/i:other.untested"), pod_build_seen[1].url)
	testing.expect(t, pod_build_seen[2].method == "DELETE" && strings.has_suffix(pod_build_seen[2].url, "/images/h/i:b.rejected"), pod_build_seen[2].url)
	testing.expect(t, strings.contains(pod_build_seen[3].url, "/libpod/build?"), pod_build_seen[3].url)

	// Setting one aside and taking that back: a second name.
	clear(&pod_build_seen)
	testing.expect_value(t, pod_mark_image(&p, "", "localhost/orcjo-runner:f-1", "", true), "")
	testing.expect(t, pod_build_seen[0].method == "POST" && strings.has_suffix(pod_build_seen[0].url, "/images/localhost/orcjo-runner:f-1/tag?repo=localhost%2Forcjo-runner&tag=f-1.rejected"), pod_build_seen[0].url)
	testing.expect_value(t, pod_mark_image(&p, "", "localhost/orcjo-runner:f-1", "", false), "")
	testing.expect(t, pod_build_seen[1].method == "DELETE" && strings.has_suffix(pod_build_seen[1].url, "/images/localhost/orcjo-runner:f-1.rejected"), pod_build_seen[1].url)

	// Removing: by name, and one that is gone is no error.
	clear(&pod_build_seen)
	testing.expect_value(t, pod_remove_image(&p, "", "localhost/orcjo-runner:fedora-45-20261218-213000"), "")
	testing.expect(t, pod_build_seen[0].method == "DELETE" && strings.has_suffix(pod_build_seen[0].url, "/libpod/images/localhost/orcjo-runner:fedora-45-20261218-213000"), pod_build_seen[0].url)
	testing.expect(t, pod_build_seen[1].method == "DELETE" && strings.has_suffix(pod_build_seen[1].url, ":fedora-45-20261218-213000.rejected"), pod_build_seen[1].url)
	// One that was set aside and can't go keeps its name: it stays in the list, as set aside.
	clear(&pod_build_seen)
	pod_build_keeps = ":f-1.rejected"
	defer pod_build_keeps = ""
	err = pod_remove_image(&p, "", "localhost/orcjo-runner:f-1")
	testing.expect(t, strings.contains(err, "it is in use"), err)
	testing.expect(t, len(pod_build_seen) == 3 && strings.has_suffix(pod_build_seen[2].url, "/images/localhost/orcjo-runner:f-1.rejected/tag?repo=localhost%2Forcjo-runner&tag=f-1"), pod_build_seen[2].url)
}

// ---- the pages ----

@(test)
test_templates_page_shows_builds :: proc(t: ^testing.T) {
	now := time.unix(1_000_000, 0)
	cur := test_snapshot()
	cur.targets = {
		{definition = "fedora-<45>", base = "fedora-45", provider = "pve", node = "pve3", template = "9301", built = 1_000_000 - 7200, next = 1_000_000 + 86400, schedule = "every Sunday at 03:00"},
		{definition = "fedora-<45>", base = "fedora-45", provider = "pve", node = "pve1", building = "ab12cd34", step = "VM 9302 <made>", since = time.unix(1_000_000 - 90, 0), schedule = "every Sunday at 03:00"},
		{definition = "arch", base = "arch", provider = "pve", node = "pve3", failed = "cloud-init <failed>", failed_at = time.unix(1_000_000 - 600, 0), retry_at = time.unix(1_000_000 + 600, 0), schedule = "every day", next = 5},
		{definition = "ubuntu", base = "ubuntu-26.04", provider = "pve", node = "pve3", next = 5, schedule = "every day"},
		{definition = "manual", base = "arch", provider = "pve", node = "pve3", template = "9305", built = 100},
		{definition = "there", base = "arch", provider = "box"},
	}
	s := Shared_Snapshot{cur = &cur, started = now, poll_interval = 5}
	s.build_stops = make(map[string]string)
	build_ask(&s, "manual", "pve", "pve3", "jo")
	defer delete(s.build_asks)
	builds := []Build_Row {
		{id = 3, handle = "ab12cd34", definition = "fedora-<45>", provider = "pve", node = "pve1", why = "", started = 1_000_000 - 90},
		{id = 2, handle = "00000002", definition = "arch", provider = "pve", node = "pve3", why = "jo", started = 1_000_000 - 700, ended = 1_000_000 - 600, result = "failed", error = "cloud-init <failed>"},
		{id = 1, handle = "00000001", definition = "arch", provider = "box", started = 5, ended = 65, result = "stopped"},
	}
	page := render_templates(&s, builds, Zone{}, now)
	for bad in ([]string{"<45>", "<made>", "<failed>"}) {
		testing.expectf(t, !strings.contains(page, bad), "%q is in the page", bad)
	}
	for good in ([]string {
		"What OrcJo builds",
		`<strong>9301</strong> <small>built 2 h 0 min ago</small>`,
		"13 Jan, 13:46 <small>every Sunday at 03:00</small>", // the next build
		`Building</span><small>VM 9302 &lt;made&gt;, for 1 min. <a href="/templates/builds/ab12cd34">Show the log</a>`,
		`Last build failed</span><small class="error">10 min ago: cloud-init &lt;failed&gt;</small>`,
		"in 10 min <small>after the failure</small>",
		"now <small>every day</small>",
		"Not built yet",
		"only when asked",
		"Build asked for",
		"Not known", // provider box does not answer in the test snapshot
		`aria-label="Build template fedora-&lt;45&gt; on pve, pve3 now">Build now</button>`,
		`<td>the schedule</td>`,
		`<td>jo</td>`,
		"Stopped",
		`<a href="/templates/builds/00000002" aria-label="Log of the build of arch on pve, pve3">Log</a>`,
	}) {
		testing.expectf(t, strings.contains(page, good), "%q is not in the page:\n%s", good, page)
	}
	// One button for each target that can be built now: not the one that builds, was asked for, or can't be reached.
	testing.expect_value(t, strings.count(page, ">Build now</button>"), 3)

	// The configuration says that it waits, with the button that stops the builds.
	b := strings.builder_make(context.temp_allocator)
	builds_notice(&b, &s)
	notice := strings.to_string(b)
	testing.expect(t, strings.contains(notice, "Template fedora-&lt;45&gt; is being built on pve, pve1.") && strings.contains(notice, `action="/templates/builds/stop"`) && strings.contains(notice, `name="all"`), notice)
	testing.expect_value(t, builds_active(&s), 2)
	testing.expect_value(t, builds_stop_all(&s, "jo"), 2)
	testing.expect(t, len(s.build_asks) == 0 && s.build_stops["ab12cd34"] == "jo")
	for handle, user in s.build_stops {
		delete(handle)
		delete(user)
	}
	delete(s.build_stops)

	// Nothing builds: no notice.
	cur.targets = cur.targets[:1]
	strings.builder_reset(&b)
	builds_notice(&b, &s)
	testing.expect_value(t, strings.to_string(b), "")

	// A restart is on its way: nothing can be asked for.
	s.restart_at = now
	testing.expect(t, !strings.contains(render_templates(&s, nil, Zone{}, now), "Build now"))
}

@(test)
test_template_removal_page :: proc(t: ^testing.T) {
	cur := test_snapshot()
	pools := make([dynamic]string, context.temp_allocator)
	append(&pools, "lin")
	cur.templates = {
		{id = "9141", provider = "pve", node = "pve3", definition = "fedora-45", built = 86400, state = .Used, pools = pools},
		{id = "9137", provider = "pve", node = "pve3", definition = "fedora-45", built = 3600, state = .Replaced},
		{id = "9130", provider = "pve", node = "pve3", definition = "fedora-45", built = 1800, state = .Replaced, machines = 1},
		{id = "localhost/img:<1>", provider = "box", definition = "x", state = .Unused},
		{id = "9100", provider = "pve", node = "pve3", state = .Unused}, // not built for a definition: not OrcJo's to remove
	}
	s := Shared_Snapshot{cur = &cur, started = time.now(), poll_interval = 5}
	page := render_templates(&s, nil, Zone{}, time.now())
	testing.expect_value(t, strings.count(page, ">Remove</a>"), 2)
	testing.expect(t, strings.contains(page, `<a href="/templates/remove?template=pve%2Fpve3%2F9137" aria-label="Remove template 9137">Remove</a>`), page)
	testing.expect(t, strings.contains(page, `<a href="/templates/remove?template=box%2F%2Flocalhost%2Fimg%3A%3C1%3E"`), page)

	// Going back, and using one again that was set aside.
	testing.expect(t, !strings.contains(page, "Go back") && !strings.contains(page, "Use again"))
	cur.templates[0].before = "9137"
	cur.templates[3].state, cur.templates[3].rejected = .Rejected, true
	page = render_templates(&s, nil, Zone{}, time.now())
	testing.expect(t, strings.contains(page, `<a href="/templates/back?template=pve%2Fpve3%2F9141" aria-label="Go back from template 9141 to the one before">Go back</a>`), page)
	testing.expect(t, strings.contains(page, "Set aside") && strings.contains(page, `<input type="hidden" name="template" value="box//localhost/img:&lt;1&gt;"><input type="hidden" name="again" value="1">`), page)
	back, back_ok := template_back_view(&s, "pve/pve3/9141", Zone{})
	testing.expect(t, back_ok && strings.contains(back.live, "Go back to template 9137?") && strings.contains(back.live, `name="template" value="pve/pve3/9141"`) && !strings.contains(back.live, "again=") , back.live)
	_, back_ok = template_back_view(&s, "pve/pve3/9137", Zone{})
	testing.expect(t, !back_ok)
	s.template_marks = make(map[string]Template_Mark, context.temp_allocator)
	s.template_marks["pve/pve3/9141"] = {reject = true}
	page = render_templates(&s, nil, Zone{}, time.now())
	testing.expect(t, strings.contains(page, "Being set aside"))
	// What pools go back to can't be removed, and they can't go back to what is being removed.
	testing.expect(t, !strings.contains(page, "/templates/remove?template=pve%2Fpve3%2F9137"), page)
	_, found := removable_template_find(&s, "pve/pve3/9137")
	testing.expect(t, !found)
	clear(&s.template_marks)
	s.template_removals = make(map[string]Template_Removal, context.temp_allocator)
	s.template_removals["pve/pve3/9137"] = {user = "jo"}
	testing.expect(t, !strings.contains(render_templates(&s, nil, Zone{}, time.now()), "Go back"))
	_, back_ok = template_back_view(&s, "pve/pve3/9141", Zone{})
	testing.expect(t, !back_ok)
	clear(&s.template_removals)

	view, ok := template_removal_view(&s, "pve/pve3/9137", Zone{})
	testing.expect(t, ok && strings.contains(view.live, "Remove template 9137?") && strings.contains(view.live, "A newer template has replaced it") && strings.contains(view.live, `name="template" value="pve/pve3/9137"`), view.live)
	view, ok = template_removal_view(&s, "box//localhost/img:<1>", Zone{})
	testing.expect(t, ok && strings.contains(view.live, "It is the newest one of its definition there") && !strings.contains(view.live, "<1>"), view.live)
	for key in ([]string{"pve/pve3/9141", "pve/pve3/9130", "pve/pve3/9100", "pve/pve1/9137", "nothing"}) {
		_, ok = template_removal_view(&s, key, Zone{})
		testing.expectf(t, !ok, "%s can be removed", key)
	}
}
