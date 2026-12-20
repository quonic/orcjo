package orcjo

import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
Check_Fake :: struct {
	calls:       [dynamic]string,
	version:     string,
	delete_code: int, // what Forgejo answers to removing a runner that is not there
	jobs_code:   int,
	repos_code:  int,
	cache_code:  int, // 0: it does not answer
	lacks:       string, // "PATH RIGHT": the Proxmox token does not have this right there
	pool_code:   int,
	content:     string, // what the build storage is for
	no_iso:      bool,
	node_off:    bool, // pve1
}

@(private = "file", thread_local)
cf: Check_Fake

@(private = "file")
check_forgejo_fake :: proc(req: Http_Request) -> (Http_Response, string) {
	append(&cf.calls, fmt.tprintf("%s %s", req.method, req.url))
	if strings.has_prefix(req.url, "http://cache") {
		return {status = cf.cache_code, sent = true}, "" if cf.cache_code != 0 else "Connection refused"
	}
	answer :: proc(code: int, body: string) -> (Http_Response, string) {
		return {status = code, sent = true, body = transmute([]u8)(body if code == 200 else `{"message":"token does not have at least one of required scope(s)"}`)}, ""
	}
	_, _, path := strings.partition(req.url, "/api/v1/")
	switch {
	case path == "version": return answer(200, fmt.tprintf(`{{"version":"%s"}}`, cf.version))
	case strings.has_suffix(path, "/actions/runners/jobs"): return answer(cf.jobs_code, "[]")
	case req.method == "DELETE": return answer(cf.delete_code, "")
	case strings.contains(path, "/actions/runners"): return answer(200, "[]")
	case strings.has_prefix(path, "repos/search"): return answer(cf.repos_code, `{"data":[]}`)
	}
	return {status = 404, sent = true}, ""
}

@(private = "file")
check_pve_fake :: proc(req: Http_Request) -> (Http_Response, string) {
	_, _, path := strings.partition(req.url, "/api2/json/")
	path = unescape(path)
	append(&cf.calls, fmt.tprintf("%s %s", req.method, path))
	reply :: proc(body: string) -> (Http_Response, string) {
		return {status = 200, sent = true, body = transmute([]u8)body}, ""
	}
	switch {
	case strings.contains(path, "type=node"):
		return reply(fmt.tprintf(`{{"data":[{{"node":"pve3","status":"online","maxmem":64,"mem":1}},{{"node":"pve1","status":"%s","maxmem":64,"mem":1}}]}}`, "offline" if cf.node_off else "online"))
	case strings.has_prefix(path, "cluster/resources"):
		return reply(`{"data":[{"vmid":9131,"type":"qemu","name":"f","node":"pve3","status":"stopped","template":1,"pool":"orcjo","tags":"orcjo"},{"vmid":9132,"type":"qemu","name":"f","node":"pve1","status":"stopped","template":1,"pool":"orcjo","tags":"orcjo"}]}`)
	case strings.has_prefix(path, "pools/"):
		return {status = cf.pool_code, sent = true, body = transmute([]u8)string(`{"data":{"poolid":"orcjo"}}`)}, ""
	case strings.has_prefix(path, "access/permissions?path="):
		at := strings.trim_prefix(path, "access/permissions?path=")
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, `{{"data":{{"%s":{{"Some.Thing":1`, at)
		for list in ([][]string{PVE_JOB_RIGHTS[:], PVE_BUILD_RIGHTS[:], {"Sys.Audit", "Sys.AccessNetwork", "Datastore.AllocateTemplate", "Datastore.Audit", "Datastore.Allocate", "Datastore.AllocateSpace", "SDN.Use", "VM.Console"}}) {
			for right in list {
				if cf.lacks != fmt.tprintf("%s %s", at, right) {
					fmt.sbprintf(&b, `,"%s":1`, right)
				}
			}
		}
		strings.write_string(&b, "}}}")
		return reply(strings.to_string(b))
	case strings.has_suffix(path, "/storage"):
		return reply(fmt.tprintf(`{{"data":[{{"storage":"local","content":"%s","active":1}},{{"storage":"local-zfs","content":"images,rootdir","active":1}}]}}`, cf.content))
	case strings.has_suffix(path, "/content?content=iso"):
		return reply(`{"data":[]}` if cf.no_iso else `{"data":[{"volid":"local:iso/win.iso"}]}`)
	case strings.has_suffix(path, "/config"):
		if cf.node_off && strings.has_prefix(path, "nodes/pve1/") {
			return {status = 595, sent = true}, ""
		}
		return reply(`{"data":{"scsi0":"local-zfs:base-9131-disk-0,size=20G","net0":"virtio=AA:BB,bridge=vmbr0","ide2":"isos:iso/x.iso,media=cdrom","ide3":"ci:vm-9131-cloudinit,media=cdrom","cores":4,"boot":"order=scsi0"}}`)
	}
	return {status = 404, sent = true}, ""
}

@(private = "file")
check_run :: proc(c: ^Checks, cfg: ^Config) -> string {
	c^ = {lines = make([dynamic]Check_Line, context.temp_allocator)}
	clear(&cf.calls)
	fj := forgejo_make("https://git.example.com/", "secret", context.temp_allocator)
	fj.transport = check_forgejo_fake
	check_setup(c, cfg, fj, "[orcjo]\n")
	out := make([dynamic]string, context.temp_allocator)
	for l in c.lines {
		if l.level != .Ok {
			append(&out, fmt.tprintf("%v %s: %s", l.level, l.what, l.text))
		}
	}
	return strings.join(out[:], "\n", context.temp_allocator)
}

@(test)
test_check_setup :: proc(t: ^testing.T) {
	good := Check_Fake {
		calls       = make([dynamic]string, context.temp_allocator),
		version     = "17.0.4+gitea-1.22.0",
		delete_code = 404,
		jobs_code   = 200,
		repos_code  = 200,
		cache_code  = 200,
		pool_code   = 200,
		content     = "iso,import,vztmpl",
	}
	cf = good
	pp := new(Pve_Provider, context.temp_allocator)
	pp.api = pve_make({"https://pve3:8006"}, "id", "s", nil, context.temp_allocator)
	pp.api.transport = check_pve_fake
	pp.pool, pp.build_storage = "orcjo", "local"
	windows, _ := distro_by_name("windows-2025")
	def := Definition{name = "win", base = windows, storage = "local-zfs", iso = "win.iso", nodes = {"pve3"}, providers = {0}, rebuild = {every = 3600}}
	pools := []Pool {
		{name = "lin", scope = "admin", labels = {"linux"}, templates = {{id = "9131", node = "pve3"}, {id = "9132", node = "pve1"}}, max = 2},
		{name = "win", scope = "admin", labels = {"windows"}, named = {{name = "win"}}, max = 1},
	}
	cfg := Config{forgejo_url = "https://git.example.com/", providers = {{name = "pve", type = &proxmox_provider, data = pp}}, pools = pools, definitions = {def}, cache = {url = "http://cache:8090"}}
	has :: proc(t: ^testing.T, text: string, wants: ..string, loc := #caller_location) {
		for want in wants {
			testing.expectf(t, strings.contains(text, want), "%q is not in %q", want, text, loc = loc)
		}
	}

	// All is well, but the Windows template is not built yet.
	c: Checks
	text := check_run(&c, &cfg)
	testing.expect_value(t, text, "Warning pool win: no template is built for @win yet. OrcJo builds it once it runs\nWarning pool win: it has no template to make machines from yet, so its jobs wait until one is built")
	ok := make([dynamic]string, context.temp_allocator)
	for l in c.lines {
		append(&ok, l.text)
	}
	has(t, strings.join(ok[:], "\n", context.temp_allocator), "version 17.0.4", "2 templates, 0 machines of OrcJo's", "the token has those that jobs need", "the storages are there", "2 at most, for linux, from 9131 on pve3, 9132 on pve1", "it answers")
	// It asks, and changes nothing: the one runner it would remove is never there.
	for call in cf.calls {
		testing.expect(t, strings.has_prefix(call, "GET ") || call == "DELETE https://git.example.com/api/v1/admin/actions/runners/0", call)
		testing.expect(t, !strings.contains(call, "secret"), call)
	}
	cfg.pools = pools[:1]
	testing.expect_value(t, check_run(&c, &cfg), "")
	// A token that can't read the resource pool may still have every right it needs.
	cf.pool_code = 403
	testing.expect_value(t, check_run(&c, &cfg), "")

	// Forgejo.
	cf = good
	cf.version = "11.0.1"
	has(t, check_run(&c, &cfg), "Failed Forgejo: its version is 11.0.1, and OrcJo needs 15 or newer")
	cf = good
	cf.jobs_code = 403
	has(t, check_run(&c, &cfg), "Failed Forgejo, scope admin: the waiting jobs can't be listed", "needs write:admin")
	cf = good
	cf.delete_code = 403
	has(t, check_run(&c, &cfg), "Failed Forgejo, scope admin: the token can't change runners", "needs write:admin")
	cf = good
	cf.repos_code, cf.cache_code = 403, 0
	has(t, check_run(&c, &cfg), "Warning Forgejo, repositories", "jobs run without the cache. The token needs read:repository", "Warning cache server: Connection refused")
	pools[0].repos = {"a/b"}
	has(t, check_run(&c, &cfg), "Failed Forgejo, repositories", "Pools with a `repos` list take no jobs")
	pools[0].repos = nil

	// Proxmox.
	cf = good
	cf.pool_code = 404
	has(t, check_run(&c, &cfg), "Failed provider pve: the resource pool orcjo can't be read")
	for lack in ([][2]string {
		{"/pool/orcjo VM.Clone", "the token lacks VM.Clone on /pool/orcjo, which every job needs"},
		{"/pool/orcjo VM.Config.Disk", "the token lacks VM.Config.Disk on /pool/orcjo, to build templates"},
		{"/pool/orcjo VM.Console", "the token lacks VM.Console on /pool/orcjo, to build Windows templates"},
		{"/nodes/pve1 Sys.Audit", "Warning provider pve, rights: the token lacks Sys.Audit on /nodes/pve1"},
		{"/nodes Sys.AccessNetwork", "the token lacks Sys.AccessNetwork on /nodes, to build templates"},
		{"/storage/local-zfs Datastore.AllocateSpace", "the token lacks Datastore.AllocateSpace on /storage/local-zfs, for the disks of template 9131's clones"},
		{"/storage/ci Datastore.AllocateSpace", "Failed provider pve, rights: the token lacks Datastore.AllocateSpace on /storage/ci"},
		{"/sdn/zones/localnetwork/vmbr0 SDN.Use", "Warning provider pve, rights: the token lacks SDN.Use on /sdn/zones/localnetwork/vmbr0"},
	}) {
		cf = good
		cf.lacks = lack[0]
		has(t, check_run(&c, &cfg), lack[1])
	}
	cf = good
	cf.content = "iso"
	has(t, check_run(&c, &cfg), `builds on pve3: storage local does not allow the content type "import"`)
	cf = good
	cf.no_iso = true
	has(t, check_run(&c, &cfg), "the Windows ISO win.iso is not on storage local")
	cf = good
	cf.node_off = true
	testing.expect_value(t, check_run(&c, &cfg), "Warning pool lin: template 9132 on pve1 is of no use now: the node is not online")
	cf = good
	cf.lacks = "/nodes/pve1 Sys.Audit" // a node that nothing uses
	lin := pools[0].templates
	pools[0].templates = lin[:1]
	testing.expect_value(t, check_run(&c, &cfg), "")
	// Builds on a node that is off, and nodes that don't exist.
	cf = good
	cf.node_off = true
	cfg.definitions[0].nodes = {"pve3", "pve1"}
	testing.expect_value(t, check_run(&c, &cfg), "Warning provider pve, builds on pve1: not checked: the node is not online")
	cf = good
	cfg.definitions[0].nodes = {"pve8"}
	testing.expect_value(t, check_run(&c, &cfg), "Failed provider pve, builds on pve8: there is no such node. Change `nodes` of template.win")
	cfg.definitions[0].nodes = {"pve3"}
	pools[0].templates = {{id = "9131", node = "pve3"}, {id = "9131", node = "pve9"}}
	testing.expect_value(t, check_run(&c, &cfg), "Failed pool lin: template 9131 on pve9: there is no such node. Change `templates`")
	pools[0].templates = lin
	cf = good
	cf.lacks = "/storage/isos Datastore.AllocateSpace" // an image that was left in a CD drive
	testing.expect_value(t, check_run(&c, &cfg), "")
	// A template that is not built yet, beside one that is; and one that is built elsewhere only.
	cf = good
	pools[0].named = {{name = "new"}}
	has(t, check_run(&c, &cfg), "Warning pool lin: no template is built for @new. Build it")
	pools[0].named = nil
	cfg.pools = pools
	pools[1].named = {{name = "win", node = "pve1"}}
	has(t, check_run(&c, &cfg), "Failed pool win: no template is built for @win on pve1. Build it")
	cfg.pools = pools[:1]
	cf = good
	pools[0].templates = {{id = "9999", node = "pve3"}}
	has(t, check_run(&c, &cfg), "Failed provider pve, template 9999 on pve3: there is no such template", "Failed pool lin: it has no template to make machines from now")
}
