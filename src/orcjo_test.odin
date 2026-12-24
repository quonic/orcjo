package orcjo

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_form_encode :: proc(t: ^testing.T) {
	got := form_encode({{"tags", "orcjo-job;p-x"}, {"file", `C:\orcjo\token`}, {"a b", "1+1=2&"}})
	testing.expect_value(t, got, "tags=orcjo-job%3Bp-x&file=C%3A%5Corcjo%5Ctoken&a%20b=1%2B1%3D2%26")
}

@(test)
test_tags_roundtrip :: proc(t: ^testing.T) {
	tags := vm_tags("win2025", "16C7117A-2fba-49df-9e68-d888743c0c30", 7, 4622, 23, "9207")
	testing.expect_value(t, tags, "orcjo-job;p-win2025;h-16c7117a-2fba-49df-9e68-d888743c0c30;r-7;j-4622;rp-23;t-9207")
	o, ok := parse_owned(Machine{id = "121", node = "pve3", status = "running", tags = tags, uptime = 30}, 1)
	testing.expect(t, ok)
	testing.expect_value(t, o.pool, "win2025")
	testing.expect_value(t, o.handle, "16c7117a-2fba-49df-9e68-d888743c0c30")
	testing.expect_value(t, o.runner_id, 7)
	testing.expect_value(t, o.job_id, 4622)
	testing.expect_value(t, o.repo_id, 23)
	testing.expect_value(t, o.template, "9207")
	testing.expect_value(t, o.id, "121")
	testing.expect_value(t, o.provider, 1)
	// Tags from before job and repository IDs, and the template's: still owned, those empty.
	o, ok = parse_owned(Machine{id = "122", tags = "orcjo-job;p-x;h-abc;r-9"})
	testing.expect(t, ok && o.runner_id == 9 && o.job_id == 0 && o.repo_id == 0 && o.template == "")
}

@(test)
test_template_tags :: proc(t: ^testing.T) {
	tags := template_tags("fedora-45", 1_797_000_000)
	testing.expect_value(t, tags, "orcjo-template;d-fedora-45;b-1797000000")
	// PVE sorts tags, and people add their own.
	name, built, ok := parse_template_tags("b-1797000000;d-fedora-45;orcjo;orcjo-template;template")
	testing.expect(t, ok && name == "fedora-45" && built == 1_797_000_000)
	_, _, ok = parse_template_tags("orcjo;template")
	testing.expect(t, !ok, "a template built for no definition")
	_, _, ok = parse_template_tags("d-fedora-45;b-1")
	testing.expect(t, !ok)
	testing.expect(t, has_template_tag(tags) && !has_template_tag("orcjo-job;p-x") && !has_template_tag("orcjo-template-x"))
	// A machine with a template's tags that its provider does not call a template: one being built.
	_, _, ok = template_of(Machine{id = "9300", tags = tags})
	testing.expect(t, !ok)

	Case :: struct {
		text:       string,
		ref:        Template_Ref,
		is_ref, ok: bool,
	}
	for c in ([]Case {
		{"@fedora-45", {name = "fedora-45"}, true, true},
		{"pve3:@win2025", {node = "pve3", name = "win2025"}, true, true},
		{"pve3:9137", {}, false, false},
		{"localhost/img@sha256:abc", {}, false, false},
		{"@", {}, true, false},
		{"@Fedora", {name = "Fedora"}, true, false},
		{"a:b:@x", {node = "a:b", name = "x"}, true, false},
	}) {
		ref, is_ref, rok := parse_template_ref(c.text)
		testing.expectf(t, is_ref == c.is_ref && rok == c.ok && (!rok || ref == c.ref), "%q: %v %v %v", c.text, ref, is_ref, rok)
	}
}

@(test)
test_pool_templates :: proc(t: ^testing.T) {
	machines := []Machine {
		{id = "9137", node = "pve3", template = true, tags = "orcjo;template"}, // built for no definition
		{id = "9140", node = "pve3", template = true, tags = template_tags("fedora-45", 100)},
		{id = "9141", node = "pve3", template = true, tags = template_tags("fedora-45", 300)},
		{id = "9142", node = "pve3", template = true, tags = template_tags("fedora-45", 200)},
		{id = "9143", node = "pve1", template = true, tags = template_tags("fedora-45", 50)},
		{id = "9144", node = "pve1", tags = template_tags("fedora-45", 400)}, // not finished
		{id = "9150", node = "pve1", template = true, tags = template_tags("arch", 500)},
		{id = "101", node = "pve1", status = "running", tags = "orcjo-job;p-x;h-a"},
	}
	ids :: proc(list: []Template) -> string {
		b := strings.builder_make(context.temp_allocator)
		for tpl in list {
			fmt.sbprintf(&b, "%s:%s ", tpl.node, tpl.id)
		}
		return strings.to_string(b)
	}
	// The newest on each node.
	testing.expect_value(t, ids(pool_templates(Pool{named = {{name = "fedora-45"}}}, machines)), "pve3:9141 pve1:9143 ")
	// One node only.
	testing.expect_value(t, ids(pool_templates(Pool{named = {{node = "pve1", name = "fedora-45"}}}, machines)), "pve1:9143 ")
	// Fixed ones stay, and one that is also the newest is not there twice.
	testing.expect_value(t, ids(pool_templates(Pool{templates = {{node = "pve3", id = "9141"}, {node = "pve2", id = "9139"}}, named = {{name = "fedora-45"}}}, machines)), "pve3:9141 pve2:9139 pve1:9143 ")
	// One that was set aside is as good as gone, until that is taken back.
	machines[2].tags = template_mark_tags(machines[2].tags, true)
	testing.expect_value(t, ids(pool_templates(Pool{named = {{name = "fedora-45"}}}, machines)), "pve3:9142 pve1:9143 ")
	testing.expect_value(t, last_build(machines, "fedora-45", "pve3"), 300)
	_, before := template_before(machines, machines[2])
	testing.expect(t, !before)
	before_id: string
	before_id, before = template_before(machines, machines[3])
	testing.expect(t, before && before_id == "9140")
	_, before = template_before(machines, machines[1]) // it is not the one in use
	testing.expect(t, !before)
	machines[2].tags = template_mark_tags(machines[2].tags, false)
	testing.expect_value(t, machines[2].tags, template_tags("fedora-45", 300))
	before_id, before = template_before(machines, machines[2])
	testing.expect(t, before && before_id == "9142")
	// Nothing built for it, or the provider did not answer.
	testing.expect_value(t, len(pool_templates(Pool{named = {{name = "ubuntu-2604"}}}, machines)), 0)
	testing.expect_value(t, len(pool_templates(Pool{named = {{name = "fedora-45"}}}, nil)), 0)
}

@(test)
test_parse_owned_ignores_others :: proc(t: ^testing.T) {
	_, ok := parse_owned(Machine{id = "103", tags = "debian;linux;server"})
	testing.expect(t, !ok, "an unrelated VM is not owned")
	_, ok = parse_owned(Machine{id = "9200", template = true, tags = "orcjo-job;p-x"})
	testing.expect(t, !ok, "templates are never job VMs")
}

@(test)
test_pve_machines :: proc(t: ^testing.T) {
	ms := pve_machines({
		{vmid = 121, node = "pve3", type = "qemu", status = "running", tags = "orcjo-job;p-x", uptime = 30, maxmem = 4096},
		{vmid = 105, node = "pve1", type = "lxc", tags = "orcjo-job"},
		{vmid = 9111, node = "pve3", type = "qemu", template = 1, maxmem = 2048},
	})
	testing.expect_value(t, len(ms), 2) // containers are not OrcJo's
	testing.expect_value(t, ms[0], Machine{id = "121", node = "pve3", status = "running", tags = "orcjo-job;p-x", uptime = 30, mem = 4096})
	testing.expect(t, ms[1].template && ms[1].id == "9111")

	tpl, ok := pve_parse_template("pve3:9111")
	testing.expect(t, ok && tpl == Template{node = "pve3", id = "9111"})
	_, ok = pve_parse_template("pve3:x")
	testing.expect(t, !ok)
	_, ok = pve_parse_template(":9111")
	testing.expect(t, !ok)
}

@(test)
test_pool_matching :: proc(t: ^testing.T) {
	pools := []Pool {
		{name = "a", scope = "admin", labels = {"orcjo-ubuntu-24.04", "linux"}},
		{name = "b", scope = "admin", labels = {"windows-vm"}},
		{name = "c", scope = "orgs/acme", labels = {"linux"}},
	}
	find :: proc(pools: []Pool, scopes, runs_on: []string, failing: map[string]bool = nil) -> []int {
		return find_pools(pools, scopes, runs_on, failing)
	}
	same :: slice.equal
	testing.expect(t, same(find(pools, {"admin"}, {"linux"}), []int{0}))
	testing.expect(t, same(find(pools, {"admin"}, {"orcjo-ubuntu-24.04", "linux"}), []int{0}))
	testing.expect(t, len(find(pools, {"admin"}, {"linux", "gpu"})) == 0, "every runs-on label must be served")
	testing.expect(t, same(find(pools, {"orgs/acme"}, {"linux"}), []int{2}), "scopes are separate")
	testing.expect(t, same(find(pools, {"orgs/acme", "admin"}, {"linux"}), []int{0, 2}), "a job can be in several scopes")
	testing.expect(t, len(find(pools, {"admin"}, {})) == 0)
	failing := make(map[string]bool, context.temp_allocator)
	failing["a"] = true
	testing.expect(t, same(find(pools, {"orgs/acme", "admin"}, {"linux"}, failing), []int{2, 0}), "failing pools come last")

	// The configuration puts the pools in their order.
	getenv :: proc(key: string) -> string {return "x"}
	cfg, err := config_load("[forgejo]\nurl = https://git.example.com/\ntoken_env = FJ\n[provider.pve]\ntype = proxmox\nurl = https://pve:8006/\ntoken_id_env = ID\ntoken_secret_env = S\n[pool.a]\nlabels = x\ntemplates = pve:1\n[pool.b]\nlabels = x\ntemplates = pve:1\npriority = 5\nrepo_max = 2\n[pool.c]\nlabels = x\ntemplates = pve:1\npriority = 10\n[pool.d]\nlabels = x\ntemplates = pve:1\npriority = 5\n", getenv, context.temp_allocator)
	testing.expect_value(t, err, "")
	names := ""
	for i in find_pools(cfg.pools, {"admin"}, {"x"}, nil) {
		names = strings.concatenate({names, cfg.pools[i].name}, context.temp_allocator)
	}
	testing.expect_value(t, names, "cbda")
	testing.expect(t, cfg.pools[1].repo_max == 2 && cfg.pools[3].repo_max == 0)
}

@(test)
test_no_pool_reason :: proc(t: ^testing.T) {
	pools := []Pool{{name = "a", scope = "admin", labels = {"linux", "x64"}}, {name = "b", scope = "admin", labels = {"gpu"}}, {name = "c", scope = "orgs/acme", labels = {"big"}}}
	testing.expect_value(t, no_pool_reason(pools, {"admin"}, {"linux", "lunix"}), "no pool for it has the label lunix")
	testing.expect_value(t, no_pool_reason(pools, {"admin"}, {"linux", "gpu"}), "no pool has all its labels together")
	testing.expect_value(t, no_pool_reason(pools, {"admin"}, {"big"}), "no pool for it has the label big") // that pool is for another scope
	testing.expect_value(t, no_pool_reason(pools, {"admin"}, {}), "it asks for no label")
}

@(test)
test_limit_unserved :: proc(t: ^testing.T) {
	pools := []Pool{{name = "a", scope = "admin", labels = {"linux"}}}
	scopes := make([dynamic]string, context.temp_allocator)
	append(&scopes, "admin")
	jobs := make([]Scoped_Job, 3 * UNSERVED_MAX, context.temp_allocator)
	for &j, i in jobs {
		j.scopes = scopes
		j.runs_on = {"linux"} if i % 3 == 0 else {"other"}
	}
	kept, left_out := limit_unserved(pools, jobs)
	testing.expect_value(t, left_out, UNSERVED_MAX)
	testing.expect_value(t, len(kept), 2 * UNSERVED_MAX)
	served := 0
	for j in kept {
		served += int(j.runs_on[0] == "linux")
	}
	testing.expect_value(t, served, UNSERVED_MAX) // every job a pool can run is kept

	s := Shared_Snapshot{started = time.now(), poll_interval = 5}
	views := make([]Job_View, JOBS_SHOWN + 3, context.temp_allocator)
	for &v, i in views {
		v = {id = i64(1000 + i), state = .Unserved if i < 10 else .Waiting}
	}
	cur := Snapshot{at = time.now(), forgejo_checked = true, jobs = views, jobs_left_out = 4}
	s.cur = &cur
	page := render_overview(&s, time.now())
	testing.expect(t, strings.contains(page, "And 7 more.") && strings.contains(page, "Job 1102<"), page)
	testing.expect(t, strings.contains(page, "Job 1006<") && !strings.contains(page, "Job 1007<"), "jobs a pool can run go first")
}

@(test)
test_merge_jobs :: proc(t: ^testing.T) {
	jobs := merge_jobs({
		{scope = "admin", ok = true, jobs = {{id = 3, handle = "c", status = "running"}, {id = 2, handle = "b-2", status = "waiting"}, {id = 1, handle = "A-1", status = "waiting"}}}, // newest first, as Forgejo
		{scope = "repos/q/x", ok = true, jobs = {{id = 1, handle = "a-1", status = "waiting"}}},
	})
	testing.expect_value(t, len(jobs), 2) // one entry per job, so it is launched once
	testing.expect_value(t, jobs[0].key, "a-1") // the oldest
	testing.expect_value(t, len(jobs[0].scopes), 2)
	testing.expect_value(t, len(jobs[1].scopes), 1)
}

@(test)
test_repo_allowed :: proc(t: ^testing.T) {
	repos := []string{"quonic/orcjo", "acme/*"}
	testing.expect(t, repo_allowed(repos, "quonic/orcjo"))
	testing.expect(t, repo_allowed(repos, "Quonic/OrcJo"), "Forgejo names ignore case")
	testing.expect(t, repo_allowed(repos, "acme/anything"))
	testing.expect(t, !repo_allowed(repos, "quonic/other"))
	testing.expect(t, !repo_allowed(repos, "acme-evil/x"))
	testing.expect(t, !repo_allowed(repos, ""), "an unknown repository is not trusted")
	testing.expect(t, repo_allowed({}, ""))
	for ok in ([]string{"a/b", "a/*"}) {
		testing.expect(t, valid_repo_pattern(ok), ok)
	}
	for bad in ([]string{"a", "*/*", "*/b", "a/", "/b", "a/b/c", "a/b*", "a b/c"}) {
		testing.expect(t, !valid_repo_pattern(bad), bad)
	}
}

@(test)
test_pick_template :: proc(t: ^testing.T) {
	pool := Pool{templates = {{node = "pve1", id = "9000"}, {node = "pve3", id = "9002"}}}
	nodes := []Node {
		{name = "pve1", online = true, mem = 30, maxmem = 64},
		{name = "pve2", online = true, mem = 0, maxmem = 64}, // no template there
		{name = "pve3", online = true, mem = 10, maxmem = 64},
	}
	tpl, ok := pick_template(pool, nodes)
	testing.expect(t, ok)
	testing.expect_value(t, tpl.node, "pve3")
	testing.expect_value(t, tpl.id, "9002")

	// A burst in one poll: each pick counts the template's memory against its node.
	ms := []Machine{{id = "9002", node = "pve3", mem = 24, template = true}, {id = "9000", node = "pve1", mem = 24, template = true}}
	reserve_template_mem(nodes, tpl, ms)
	testing.expect_value(t, nodes[2].mem, 34) // pve3: 64-34=30 free, pve1: 34 free
	tpl, ok = pick_template(pool, nodes)
	testing.expect(t, ok && tpl.node == "pve1")

	nodes[0].mem = 30
	nodes[2].online = false
	tpl, ok = pick_template(pool, nodes)
	testing.expect(t, ok && tpl.node == "pve1")

	// A provider without placement: one node, the first template wins.
	single := Pool{templates = {{id = "ubuntu"}, {id = "ubuntu-2"}}}
	fake := Provider{name = "x", type = &fake_provider_type}
	ns, _ := provider_nodes(&fake)
	testing.expect_value(t, len(ns), 1)
	tpl, ok = pick_template(single, ns)
	testing.expect(t, ok && tpl.id == "ubuntu")
	// Its memory is not known. A second job in the same poll goes there too.
	reserve_template_mem(ns, tpl, {{id = "ubuntu", mem = 4 << 30, template = true}})
	tpl, ok = pick_template(single, ns)
	testing.expect(t, ok && tpl.id == "ubuntu")
	// Of nodes that are all too full, the least full one.
	full := []Node{{name = "pve1", online = true, mem = 80, maxmem = 64}, {name = "pve3", online = true, mem = 70, maxmem = 64}}
	tpl, ok = pick_template(pool, full)
	testing.expect(t, ok && tpl.node == "pve3")
}

@(test)
test_scope_prefix :: proc(t: ^testing.T) {
	cases := []struct {
		src: string,
		out: string,
		ok:  bool,
	} {
		{"global", "admin", true},
		{"user", "user", true},
		{"org:acme", "orgs/acme", true},
		{"repo:quonic/runepad", "repos/quonic/runepad", true},
		{"repo:quonic", "", false},
		{"org:a/b", "", false},
		{"bogus", "", false},
	}
	for c in cases {
		got, ok := scope_prefix(c.src)
		defer if ok && got != "admin" && got != "user" {delete(got)}
		testing.expectf(t, ok == c.ok && got == c.out, "scope_prefix(%q) = %q, %v", c.src, got, ok)
	}
}

@(test)
test_config_load :: proc(t: ^testing.T) {
	src := `
[orcjo]
poll_interval = 3   ; seconds

[forgejo]
url = https://git.example.com/
token_env = FJ

[provider.pve]
type = proxmox
url = https://pve3.example.com:8006/, https://pve1.example.com:8006   ; fallback
token_id_env = ID
token_secret_env = SECRET
resolve = pve3.example.com:8006:192.0.2.3, pve1.example.com:8006:192.0.2.1

[pool.win2025]
os = windows
labels = windows-vm
templates = pve3:9200, pve1:9201
max = 2

[pool.ubuntu]
provider = pve
labels = orcjo-ubuntu-24.04, linux
templates = pve3:9100
scope = org:acme
`
	getenv :: proc(key: string) -> string {
		switch key {
		case "FJ": return "fjtoken"
		case "ID": return "root@pam!orcjo"
		case "SECRET": return "s3cret"
		}
		return ""
	}
	cfg, err := config_load(src, getenv, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect_value(t, cfg.poll_interval, 3)
	testing.expect_value(t, cfg.forgejo_token, "fjtoken")
	testing.expect_value(t, len(cfg.providers), 1)
	pr := cfg.providers[0]
	testing.expect_value(t, pr.name, "pve")
	testing.expect_value(t, pr.type.name, "proxmox")
	pp := (^Pve_Provider)(pr.data)
	testing.expect_value(t, pp.auth, "Authorization: PVEAPIToken=root@pam!orcjo=s3cret")
	testing.expect_value(t, pp.pool, "orcjo")
	testing.expect_value(t, len(pp.bases), 2)
	testing.expect_value(t, pp.bases[1], "https://pve1.example.com:8006/api2/json")
	testing.expect_value(t, len(pp.resolve), 2)
	testing.expect_value(t, len(cfg.pools), 2)
	u := cfg.pools[0] // sorted: ubuntu, win2025
	testing.expect_value(t, u.name, "ubuntu")
	testing.expect_value(t, u.scope, "orgs/acme")
	testing.expect_value(t, len(u.labels), 2)
	testing.expect_value(t, u.os, Os_Kind.Linux)
	w := cfg.pools[1]
	testing.expect_value(t, w.os, Os_Kind.Windows)
	testing.expect_value(t, w.max, 2)
	testing.expect_value(t, w.templates[1].node, "pve1")
	testing.expect_value(t, w.templates[1].id, "9201")
	testing.expect_value(t, w.scope, "admin")
	testing.expect_value(t, w.provider, 0) // the only provider, by default

	_, err = config_load("[forgejo]\nurl = x\ntoken_env = NOPE\n", getenv, context.temp_allocator)
	testing.expect(t, strings.contains(err, "NOPE"), err)

	fj := "[forgejo]\nurl = x\ntoken_env = FJ\n"
	pve := "[provider.pve]\ntype = proxmox\nurl = https://a:8006/\ntoken_id_env = ID\ntoken_secret_env = SECRET\n"
	bad :: proc(t: ^testing.T, src, want: string, getenv: proc(key: string) -> string, loc := #caller_location) {
		_, err := config_load(src, getenv, context.temp_allocator)
		testing.expectf(t, strings.contains(err, want), "want %q in %q", want, err, loc = loc)
	}
	cat :: proc(parts: ..string) -> string {return strings.concatenate(parts, context.temp_allocator)}
	bad(t, cat(fj, "[provider.pve]\ntype = proxmox\nurl = https://a:8006/, pve1:8006\n"), "pve1:8006", getenv)
	bad(t, cat(fj, "[proxmox]\nurl = https://a:8006/\n"), "[provider.NAME]", getenv)
	bad(t, cat(fj, "[pool.a]\nlabels = a\ntemplates = pve:1\n"), "no [provider.NAME]", getenv)
	bad(t, cat(fj, "[provider.x]\ntype = vmware\n"), "type must be one of: proxmox, podman", getenv)
	bad(t, cat(fj, pve, "[pool.a]\nprovider = nope\nlabels = a\ntemplates = pve:1\n"), "no [provider.nope]", getenv)
	bad(t, cat(fj, pve, "[pool.a]\nlabels = a\ntemplates = 9100\n"), "expected node:vmid", getenv)
	bad(t, cat(fj, pve, "[pool.a]\nlabels = a\ntemplates = @Fedora\n"), "expected @NAME", getenv)
	bad(t, cat(fj, pve, "[pool.a]\nlabels = a\n"), "templates is required", getenv)
	cfg, err = config_load(cat(fj, pve, "[pool.a]\nlabels = a\ntemplates = @fedora-45, pve3:@win2025, pve1:9100\n"), getenv, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect(t, len(cfg.pools[0].templates) == 1 && len(cfg.pools[0].named) == 2)
	testing.expect_value(t, cfg.pools[0].named[0], Template_Ref{name = "fedora-45"})
	testing.expect_value(t, cfg.pools[0].named[1], Template_Ref{node = "pve3", name = "win2025"})
	two := cat(pve, "[provider.pve-b]\ntype = proxmox\nurl = https://b:8006/\ntoken_id_env = ID\ntoken_secret_env = SECRET\n")
	bad(t, cat(fj, two, "[pool.a]\nlabels = a\ntemplates = pve:1\n"), "provider is required", getenv)
	cfg, err = config_load(cat(fj, two, "[pool.a]\nprovider = pve-b\nlabels = a\ntemplates = pve:1\n"), getenv, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect_value(t, cfg.pools[0].provider, 1) // providers sorted by name: pve, pve-b
}

@(test)
test_pve_fail_over :: proc(t: ^testing.T) {
	Case :: struct {
		method, path: string,
		resp:         Http_Response,
		err:          string,
		want:         bool,
	}
	PING :: "nodes/pve1/qemu/100/agent/ping"
	cases := []Case {
		{"GET", "version", {status = 200}, "", false},
		{"POST", "version", {status = 500}, "", true},
		{"GET", "version", {status = 595}, "", true},
		{"DELETE", "version", {status = 404}, "", false},
		{"GET", "version", {status = 401}, "", false},
		{"POST", "version", {sent = false}, "Failed to connect", true}, // never reached the node
		{"POST", "version", {sent = true}, "Operation timed out", false}, // the node may have cloned
		{"GET", "version", {sent = true}, "Operation timed out", true},
		{"POST", PING, {status = 500}, "", false}, // the VM is still booting
		{"POST", PING, {status = 595}, "", true},
		{"POST", PING, {sent = false}, "Failed to connect", true},
	}
	for c in cases {
		testing.expectf(t, pve_fail_over(c.method, c.path, c.resp, c.err) == c.want, "%v", c)
	}
}

// fake_pve_transport: pve1 is down (no connection), pve2 answers 500, pve3 answers 200.
@(private = "file")
fake_pve_calls: [dynamic]string

@(private = "file")
fake_pve_transport :: proc(req: Http_Request) -> (Http_Response, string) {
	append(&fake_pve_calls, req.url)
	switch {
	case strings.has_prefix(req.url, "https://pve1"):
		return {sent = false}, "Failed to connect to pve1 port 8006"
	case strings.has_prefix(req.url, "https://pve2"):
		return {status = 500, body = transmute([]u8)string(`{"message":"no quorum"}`), sent = true}, ""
	}
	if strings.contains(req.url, "missing") {
		return {status = 404, sent = true}, ""
	}
	return {status = 200, body = transmute([]u8)string(`{"data":"ok"}`), sent = true}, ""
}

@(test)
test_pve_endpoint_fallback :: proc(t: ^testing.T) {
	fake_pve_calls = make([dynamic]string, context.temp_allocator)
	p := pve_make({"https://pve1:8006/", "https://pve2:8006", "https://pve3:8006"}, "id", "s", nil, context.temp_allocator)
	p.transport = fake_pve_transport

	s: string
	err := pve_call(p, "GET", "version", &s, {"a", "b"})
	testing.expect_value(t, err, "")
	testing.expect_value(t, s, "ok")
	testing.expect_value(t, len(fake_pve_calls), 3)
	testing.expect_value(t, fake_pve_calls[2], "https://pve3:8006/api2/json/version?a=b")
	testing.expect_value(t, p.current^, 2) // remembered

	// The next request goes straight to pve3, and a 4xx there is final.
	clear(&fake_pve_calls)
	err = pve_call(p, "GET", "missing", cast(^int)nil)
	testing.expect(t, strings.contains(err, "HTTP 404"), err)
	testing.expect_value(t, len(fake_pve_calls), 1)

	// Nothing answers: every endpoint is tried once and the last error is returned.
	q := pve_make({"https://pve1:8006", "https://pve2:8006"}, "id", "s", nil, context.temp_allocator)
	q.transport = fake_pve_transport
	clear(&fake_pve_calls)
	err = pve_call(q, "POST", "nodes/pve1/qemu/100/status/start", cast(^int)nil)
	testing.expect(t, strings.contains(err, "no quorum"), err)
	testing.expect_value(t, len(fake_pve_calls), 2)
	testing.expect_value(t, q.current^, 0)

	// pve2's answer is reported, not pve1's "can't connect" that came after it.
	q.current^ = 1
	clear(&fake_pve_calls)
	err = pve_call(q, "GET", "version", cast(^int)nil)
	testing.expect(t, strings.contains(err, "no quorum"), err)
	testing.expect_value(t, len(fake_pve_calls), 2)

	testing.expect_value(t, pve_host("https://pve3.example.com:8006/api2/json"), "pve3.example.com:8006")
}

@(test)
test_strip_comment :: proc(t: ^testing.T) {
	testing.expect_value(t, strip_comment("  5   ; seconds "), "5")
	testing.expect_value(t, strip_comment("a#b;c"), "a#b;c")
	testing.expect_value(t, strip_comment("x\t# note"), "x")
	testing.expect_value(t, strip_comment(""), "")
}

@(test)
test_job_message :: proc(t: ^testing.T) {
	s := job_message_json("https://git.example.com/", "u-1", "h-1", {"windows-vm", "x"})
	Msg :: struct {
		url, uuid, label, handle: string,
		labels:                   []string,
	}
	m: Msg
	testing.expect(t, json.unmarshal_string(s, &m, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, m.label, "windows-vm")
	testing.expect_value(t, len(m.labels), 2)
	testing.expect_value(t, m.handle, "h-1")
}

@(test)
test_runner_handle :: proc(t: ^testing.T) {
	h, ok := runner_handle(Fj_Runner{ephemeral = true, description = "orcjo:abc"})
	testing.expect(t, ok && h == "abc")
	_, ok = runner_handle(Fj_Runner{ephemeral = false, description = "orcjo:abc"})
	testing.expect(t, !ok, "never touch non-ephemeral runners")
	_, ok = runner_handle(Fj_Runner{ephemeral = true, name = "win-runner"})
	testing.expect(t, !ok)
}

@(test)
test_stuck_reason :: proc(t: ^testing.T) {
	p := Pool{assign_timeout = 600, max_lifetime = 10800}
	keep :: proc(t: ^testing.T, p: Pool, f: Vm_Facts, loc := #caller_location) {
		kind, reason := stuck_reason(p, f)
		testing.expectf(t, kind == .None && reason == "", "want it kept, got %v %q", kind, reason, loc = loc)
	}
	reap :: proc(t: ^testing.T, p: Pool, f: Vm_Facts, want_kind: End_Kind, want: string, loc := #caller_location) {
		kind, got := stuck_reason(p, f)
		testing.expectf(t, kind == want_kind && strings.contains(got, want), "want %v %q, got %v %q", want_kind, want, kind, got, loc = loc)
	}
	// Booting, job still waiting: keep until assign_timeout, then reap.
	keep(t, p, {uptime = 30, jobs_known = true, job_waiting = true})
	reap(t, p, {uptime = 601, jobs_known = true, job_waiting = true}, .Not_Taken, "not taken")
	// Job taken and running, quiet or not: the runner is active.
	keep(t, p, {uptime = 5000, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "active"})
	// Running, and the runner out of touch: Forgejo decides when the job has failed.
	keep(t, p, {uptime = 5000, jobs_known = true, job_running = true, runner_checked = true, runner_found = true, runner_status = "offline"})
	// Job cancelled before pickup: idle runner with the job gone, reaped after the grace, at any uptime.
	keep(t, p, {uptime = 40, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "idle", idle_for = 10 * time.Second})
	reap(t, p, {uptime = 40, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "idle", idle_for = IDLE_GRACE}, .Idle, "runner idle")
	// With the job's status (read:repository): reaped at once when the job is over.
	reap(t, p, {uptime = 40, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "idle", job_status = "cancelled"}, .Cancelled, "job cancelled")
	// Taken by another runner (running): only the idle grace applies.
	keep(t, p, {uptime = 40, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "idle", job_status = "running", idle_for = 10 * time.Second})
	// Unknown job list: idleness proves nothing.
	keep(t, p, {uptime = 700, jobs_known = false, runner_checked = true, runner_found = true, runner_status = "idle", idle_for = time.Hour})
	// Runner not connected yet while booting (offline), job already gone: keep until assign_timeout.
	keep(t, p, {uptime = 60, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "offline"})
	reap(t, p, {uptime = 601, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "offline"}, .Offline, "offline")
	// Job done, ephemeral runner removed, VM about to power off.
	keep(t, p, {uptime = 120, jobs_known = true, runner_checked = true, runner_found = false})
	keep(t, p, {uptime = 5000, jobs_known = true, runner_checked = true, runner_found = false, gone_for = 10 * time.Second})
	keep(t, p, {uptime = 120, jobs_known = true, runner_checked = true, runner_found = false, gone_for = GONE_GRACE})
	reap(t, p, {uptime = 601, jobs_known = true, runner_checked = true, runner_found = false, gone_for = GONE_GRACE}, .Runner_Gone, "runner gone")
	// It hangs in its shutdown: the job ended as it should all the same.
	reap(t, p, {uptime = 601, jobs_known = true, runner_checked = true, runner_found = false, gone_for = GONE_GRACE, job_status = "success"}, .Finished, "did not power off")
	reap(t, p, {uptime = 10801, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "active"}, .Max_Lifetime, "max_lifetime")
}

@(test)
test_warm_tags :: proc(t: ^testing.T) {
	tags := warm_tags("ubuntu", "9101")
	testing.expect_value(t, tags, "orcjo-warm;p-ubuntu;t-9101")
	o, ok := parse_owned(Machine{id = "130", node = "pve3", status = "running", tags = tags, uptime = 40})
	testing.expect(t, ok)
	testing.expect(t, o.warm)
	testing.expect_value(t, o.pool, "ubuntu")
	testing.expect_value(t, o.template, "9101")
	testing.expect_value(t, o.handle, "")
	testing.expect_value(t, o.runner_id, 0)

	// Assigned: job tags with the assignment time; job age counts from it, not from boot.
	tags = vm_tags("ubuntu", "abc", 7, 8, 9, "9101", 1_000_000)
	testing.expect_value(t, tags, "orcjo-job;p-ubuntu;h-abc;r-7;j-8;rp-9;t-9101;a-1000000")
	o, ok = parse_owned(Machine{id = "130", status = "running", tags = tags, uptime = 3000})
	testing.expect(t, ok && !o.warm && o.assigned == 1_000_000)
	testing.expect_value(t, job_age(o, 1_000_030), 30)
	o.assigned = 0
	testing.expect_value(t, job_age(o, 1_000_030), 3000)

	// Both tags (never written by OrcJo): treated as a job VM.
	o, ok = parse_owned(Machine{id = "131", tags = "orcjo-warm;orcjo-job;p-x;h-abc"})
	testing.expect(t, ok && !o.warm)
}

@(test)
test_warm_stale_reason :: proc(t: ^testing.T) {
	p := Pool{templates = {{node = "pve3", id = "9101"}, {node = "pve1", id = "9102"}}, warm_max_age = 3600}
	o := Owned_Vm{node = "pve3", template = "9101", status = "running", uptime = 100, warm = true}
	testing.expect_value(t, warm_stale_reason(p, o), "")
	o.status = "stopped"
	testing.expect_value(t, warm_stale_reason(p, o), "stopped")
	o.status = "running"
	o.uptime = 3601
	testing.expect(t, strings.contains(warm_stale_reason(p, o), "warm_max_age"))
	o.uptime = 100
	o.template = "9100" // the pool's template on pve3 was replaced
	testing.expect(t, strings.contains(warm_stale_reason(p, o), "template 9100"))
	o.template = "9102" // the template exists, on another node
	testing.expect(t, warm_stale_reason(p, o) != "")
}

@(test)
test_warm_order_and_refills :: proc(t: ^testing.T) {
	vms := []Owned_Vm{{id = "1", uptime = 10}, {id = "20", uptime = 500}, {id = "3", uptime = 500}, {id = "4", uptime = 90}}
	warm_order(vms)
	testing.expect(t, vms[0].id == "3" && vms[1].id == "20" && vms[2].id == "4" && vms[3].id == "1", "longest up first, then by id")

	p := Pool{max = 4, warm = 2}
	testing.expect_value(t, warm_refills(p, 0, 0), 2)
	testing.expect_value(t, warm_refills(p, 1, 3), 1)
	testing.expect_value(t, warm_refills(p, 0, 3), 1) // only one slot left under max
	testing.expect_value(t, warm_refills(p, 0, 4), 0)
	testing.expect_value(t, warm_refills(p, 2, 2), 0)
	testing.expect_value(t, warm_refills(p, 3, 3), 0) // more than warm: tend_warm trims, refill adds none
	p.warm = 0
	testing.expect_value(t, warm_refills(p, 0, 0), 0)
}

@(test)
test_config_warm :: proc(t: ^testing.T) {
	getenv :: proc(key: string) -> string {return "x"}
	base := "[forgejo]\nurl = https://git.example.com/\ntoken_env = FJ\n[provider.pve]\ntype = proxmox\nurl = https://pve:8006/\ntoken_id_env = ID\ntoken_secret_env = S\n"
	pools := "[pool.a]\nlabels = a\ntemplates = pve:9100\nmax = 3\nwarm = 2\nwarm_max_age = 600\n[pool.b]\nlabels = b\ntemplates = pve:9101\n"

	cfg, err := config_load(strings.concatenate({base, pools}, context.temp_allocator), getenv, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect(t, cfg.warm)
	testing.expect_value(t, cfg.pools[0].warm, 2)
	testing.expect_value(t, cfg.pools[0].warm_max_age, 600)
	testing.expect_value(t, cfg.pools[1].warm, 0) // off unless asked for
	testing.expect_value(t, cfg.pools[1].warm_max_age, 3600)

	cfg, err = config_load(strings.concatenate({"[orcjo]\nwarm = off\n", base, pools}, context.temp_allocator), getenv, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect(t, !cfg.warm)
	testing.expect_value(t, cfg.pools[0].warm, 0) // the global switch wins

	_, err = config_load(strings.concatenate({"[orcjo]\nwarm = maybe\n", base, pools}, context.temp_allocator), getenv, context.temp_allocator)
	testing.expect(t, strings.contains(err, "warm"), err)

	_, err = config_load(strings.concatenate({base, "[pool.a]\nlabels = a\ntemplates = pve:9100\nmax = 1\nwarm = 2\n"}, context.temp_allocator), getenv, context.temp_allocator)
	testing.expect(t, strings.contains(err, "may not exceed max"), err)

	testing.expect_value(t, cfg.pools[0].keep_failed, 0)
	keep :: proc(t: ^testing.T, base, more: string, getenv: proc(key: string) -> string) -> (Config, string) {
		return config_load(strings.concatenate({base, "[pool.a]\nlabels = a\ntemplates = pve:9100\n", more}, context.temp_allocator), getenv, context.temp_allocator)
	}
	cfg, err = keep(t, base, "max = 2\nkeep_failed = 1800\n", getenv)
	testing.expect(t, err == "" && cfg.pools[0].keep_failed == 1800, err)
	_, err = keep(t, base, "max = 1\nkeep_failed = 1800\n", getenv)
	testing.expect(t, strings.contains(err, "max = 2 or more"), err)
	_, err = keep(t, base, "max = 2\nkeep_failed = 30\n", getenv)
	testing.expect(t, strings.contains(err, "at least 60"), err)
	_, err = config_load(strings.concatenate({base, "[provider.pod]\ntype = podman\nurl = unix:///run/p.sock\n[pool.a]\nprovider = pod\nrepos = a/b\nlabels = a\ntemplates = localhost/x\nmax = 2\nkeep_failed = 1800\n"}, context.temp_allocator), getenv, context.temp_allocator)
	testing.expect(t, strings.contains(err, "can't keep a machine"), err)
}

@(test)
test_kept_tags :: proc(t: ^testing.T) {
	m := Machine{id = "121", node = "pve1", status = "running", tags = kept_tags("lin", "ABC-1", 11, 5, "9100", 1_797_475_076)}
	testing.expect_value(t, m.tags, "orcjo-kept;p-lin;h-abc-1;j-11;rp-5;t-9100;k-1797475076")
	o, ok := parse_owned(m)
	testing.expect(t, ok && o.kept && !o.warm && o.pool == "lin" && o.handle == "abc-1" && o.until == 1_797_475_076 && o.runner_id == 0 && o.job_id == 11 && o.repo_id == 5 && o.template == "9100")
	m.tags = "orcjo-job;orcjo-kept;p-lin;h-a"
	o, ok = parse_owned(m)
	testing.expect(t, ok && !o.kept && !o.warm)
	m.tags = "orcjo-warm;p-lin;t-9100"
	o, ok = parse_owned(m)
	testing.expect(t, ok && !o.kept && o.warm)
}

@(test)
test_example_config :: proc(t: ^testing.T) {
	getenv :: proc(key: string) -> string {return "x"}
	cfg, err := config_load(#load("../orcjo.example.ini", string), getenv, context.temp_allocator)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(cfg.providers), 1)
	testing.expect_value(t, len(cfg.pools), 2)
}

@(test)
test_pool_trouble :: proc(t: ^testing.T) {
	now := time.unix(1_000_000, 0)
	tr: Pool_Trouble
	trouble_add(&tr, now)
	testing.expect(t, tr.failures == 1 && tr.until == {} && tr.since == now)
	// From the second on, each waits twice as long as the one before, up to a limit.
	for want in ([]time.Duration{1, 2, 4, 8, 15, 15}) {
		trouble_add(&tr, now)
		testing.expect_value(t, time.diff(now, tr.until), want * time.Minute)
		// The others that were started with it change nothing.
		n := tr.failures
		trouble_add(&tr, time.time_add(now, 30 * time.Second))
		testing.expect(t, tr.failures == n && time.diff(now, tr.until) == want * time.Minute)
		now = tr.until
	}
	// Only a machine from after the first failure shows that the pool works.
	tr = {failures = 2, since = time.unix(1000, 0)}
	testing.expect(t, trouble_over(tr, 50, time.unix(1060, 0)))
	testing.expect(t, !trouble_over(tr, 70, time.unix(1060, 0)))
}

@(test)
test_agent_has_address :: proc(t: ^testing.T) {
	has :: proc(text: string) -> bool {
		list: []Agent_Interface
		assert(json.unmarshal(transmute([]u8)text, &list, allocator = context.temp_allocator) == nil)
		return agent_has_address(list)
	}
	LO :: `{"name":"lo","hardware-address":"00:00:00:00:00:00","ip-addresses":[{"ip-address-type":"ipv4","ip-address":"127.0.0.1","prefix":8},{"ip-address-type":"ipv6","ip-address":"::1","prefix":128}]}`
	// As PVE 9 gave it on the day the DHCP server had no addresses left.
	testing.expect(t, !has(`[` + LO + `,{"name":"eth0","hardware-address":"a2:69:69:7e:45:e5","ip-addresses":[{"ip-address-type":"ipv6","ip-address":"fe80::a069:69ff:fe7e:45e5","prefix":64}]}]`))
	testing.expect(t, !has(`[` + LO + `,{"name":"eth0"}]`))
	testing.expect(t, !has(`[{"name":"Ethernet","ip-addresses":[{"ip-address":"169.254.7.8"}]}]`))
	testing.expect(t, has(`[` + LO + `,{"name":"eth0","ip-addresses":[{"ip-address":"fe80::1"},{"ip-address":"192.168.2.7"}]}]`))
	testing.expect(t, has(`[{"name":"eth0","ip-addresses":[{"ip-address":"2001:db8::7"}]}]`))
}

@(test)
test_pve_mac :: proc(t: ^testing.T) {
	a := pve_mac("pve1.example.com:8006", 116, 0)
	testing.expect_value(t, a, pve_mac("pve1.example.com:8006", 116, 0))
	first, _ := strconv.parse_int(a[:2], 16)
	testing.expect(t, len(a) == 17 && first & 3 == 2, a) // one card's, given out locally
	seen := make(map[string]bool, 0, context.temp_allocator)
	n := 0
	for seed in ([]string{"pve1.example.com:8006", "other:8006"}) {
		for vmid in ([]int{100, 101, 116, 999, 9999, 65536, 999_999_999}) {
			for card in ([]int{0, 1, 31}) {
				seen[pve_mac(seed, vmid, card)] = true
				n += 1
			}
		}
	}
	testing.expect_value(t, len(seen), n)

	net, ok := pve_net_with_mac("virtio=A2:69:69:E4:02:E1,bridge=vmbr0,tag=2", "02:00:00:00:00:01")
	testing.expect(t, ok && net == "virtio=02:00:00:00:00:01,bridge=vmbr0,tag=2", net)
	net, ok = pve_net_with_mac("model=virtio,macaddr=A2:69:69:E4:02:E1,bridge=vmbr0", "02:00:00:00:00:01")
	testing.expect(t, ok && net == "model=virtio,macaddr=02:00:00:00:00:01,bridge=vmbr0", net)
	_, ok = pve_net_with_mac("virtio,bridge=vmbr0", "02:00:00:00:00:01")
	testing.expect(t, !ok)
}
