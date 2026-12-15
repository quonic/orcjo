package orcjo

import "core:encoding/json"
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
	tags := vm_tags("win2025", "16C7117A-2fba-49df-9e68-d888743c0c30", 7, 4622, 23)
	testing.expect_value(t, tags, "orcjo-job;p-win2025;h-16c7117a-2fba-49df-9e68-d888743c0c30;r-7;j-4622;rp-23")
	o, ok := parse_owned(Pve_Vm{vmid = 121, node = "pve3", type = "qemu", status = "running", tags = tags, uptime = 30})
	testing.expect(t, ok)
	testing.expect_value(t, o.pool, "win2025")
	testing.expect_value(t, o.handle, "16c7117a-2fba-49df-9e68-d888743c0c30")
	testing.expect_value(t, o.runner_id, 7)
	testing.expect_value(t, o.job_id, 4622)
	testing.expect_value(t, o.repo_id, 23)
	testing.expect_value(t, o.vmid, 121)
	// Tags from before job and repository IDs: still owned, IDs zero.
	o, ok = parse_owned(Pve_Vm{vmid = 122, type = "qemu", tags = "orcjo-job;p-x;h-abc;r-9"})
	testing.expect(t, ok && o.runner_id == 9 && o.job_id == 0 && o.repo_id == 0)
}

@(test)
test_parse_owned_ignores_others :: proc(t: ^testing.T) {
	_, ok := parse_owned(Pve_Vm{vmid = 103, type = "qemu", tags = "debian;linux;server"})
	testing.expect(t, !ok, "an unrelated VM is not owned")
	_, ok = parse_owned(Pve_Vm{vmid = 9200, type = "qemu", template = 1, tags = "orcjo-job;p-x"})
	testing.expect(t, !ok, "templates are never job VMs")
	_, ok = parse_owned(Pve_Vm{vmid = 105, type = "lxc", tags = "orcjo-job"})
	testing.expect(t, !ok, "containers are not handled yet")
}

@(test)
test_pool_matching :: proc(t: ^testing.T) {
	pools := []Pool {
		{name = "a", scope = "admin", labels = {"orcjo-ubuntu-24.04", "linux"}},
		{name = "b", scope = "admin", labels = {"windows-vm"}},
		{name = "c", scope = "orgs/acme", labels = {"linux"}},
	}
	i, ok := find_pool(pools, "admin", {"linux"})
	testing.expect(t, ok && i == 0)
	i, ok = find_pool(pools, "admin", {"orcjo-ubuntu-24.04", "linux"})
	testing.expect(t, ok && i == 0)
	_, ok = find_pool(pools, "admin", {"linux", "gpu"})
	testing.expect(t, !ok, "every runs-on label must be served")
	i, ok = find_pool(pools, "orgs/acme", {"linux"})
	testing.expect(t, ok && i == 2, "scopes are separate")
	_, ok = find_pool(pools, "admin", {})
	testing.expect(t, !ok)
}

@(test)
test_pick_template :: proc(t: ^testing.T) {
	pool := Pool{templates = {{node = "pve1", vmid = 9000}, {node = "pve3", vmid = 9002}}}
	nodes := []Pve_Node {
		{node = "pve1", status = "online", mem = 30, maxmem = 64},
		{node = "pve2", status = "online", mem = 0, maxmem = 64}, // no template there
		{node = "pve3", status = "online", mem = 10, maxmem = 64},
	}
	tpl, ok := pick_template(pool, nodes)
	testing.expect(t, ok)
	testing.expect_value(t, tpl.node, "pve3")
	testing.expect_value(t, tpl.vmid, 9002)
	nodes[2].status = "offline"
	tpl, ok = pick_template(pool, nodes)
	testing.expect(t, ok && tpl.node == "pve1")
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

[proxmox]
url = https://pve1.example.com:8006/
token_id_env = ID
token_secret_env = SECRET
resolve = pve1.example.com:8006:192.0.2.1

[pool.win2025]
os = windows
labels = windows-vm
templates = pve3:9200, pve1:9201
max = 2

[pool.ubuntu]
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
	testing.expect_value(t, cfg.pve_secret, "s3cret")
	testing.expect_value(t, cfg.pve_pool, "orcjo")
	testing.expect_value(t, len(cfg.pve_resolve), 1)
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
	testing.expect_value(t, w.templates[1].vmid, 9201)
	testing.expect_value(t, w.scope, "admin")

	_, err = config_load("[forgejo]\nurl = x\ntoken_env = NOPE\n", getenv, context.temp_allocator)
	testing.expect(t, strings.contains(err, "NOPE"), err)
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
		testing.expectf(t, stuck_reason(p, f) == "", "kept, got %q", stuck_reason(p, f), loc = loc)
	}
	reap :: proc(t: ^testing.T, p: Pool, f: Vm_Facts, want: string, loc := #caller_location) {
		got := stuck_reason(p, f)
		testing.expectf(t, strings.contains(got, want), "want %q, got %q", want, got, loc = loc)
	}
	// Booting, job still waiting: keep until assign_timeout, then reap.
	keep(t, p, {uptime = 30, jobs_known = true, job_waiting = true})
	reap(t, p, {uptime = 601, jobs_known = true, job_waiting = true}, "not taken")
	// Job taken and running, quiet or not: the runner is active.
	keep(t, p, {uptime = 5000, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "active"})
	// Job cancelled before pickup: idle runner with the job gone, reaped after the grace, at any uptime.
	keep(t, p, {uptime = 40, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "idle", idle_for = 10 * time.Second})
	reap(t, p, {uptime = 40, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "idle", idle_for = IDLE_GRACE}, "runner idle")
	// With the job's status (read:repository): reaped at once when the job is over.
	reap(t, p, {uptime = 40, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "idle", job_status = "cancelled"}, "job cancelled")
	// Taken by another runner (running): only the idle grace applies.
	keep(t, p, {uptime = 40, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "idle", job_status = "running", idle_for = 10 * time.Second})
	// Unknown job list: idleness proves nothing.
	keep(t, p, {uptime = 700, jobs_known = false, runner_checked = true, runner_found = true, runner_status = "idle", idle_for = time.Hour})
	// Runner not connected yet while booting (offline), job already gone: keep until assign_timeout.
	keep(t, p, {uptime = 60, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "offline"})
	reap(t, p, {uptime = 601, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "offline"}, "offline")
	// Job done, ephemeral runner removed, VM about to power off.
	keep(t, p, {uptime = 120, jobs_known = true, runner_checked = true, runner_found = false})
	reap(t, p, {uptime = 601, jobs_known = true, runner_checked = true, runner_found = false}, "runner gone")
	reap(t, p, {uptime = 10801, jobs_known = true, runner_checked = true, runner_found = true, runner_status = "active"}, "max_lifetime")
}
