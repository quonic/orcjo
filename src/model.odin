package orcjo

// Pure helpers: machine ownership tags, label matching, node choice, mailbox payloads.

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

// A job machine carries its whole state in its tag string (PVE tags on Proxmox; each provider
// stores it its own way), so OrcJo can restart at any time:
//   orcjo-job;p-<pool>;h-<job handle>;r-<runner id>;j-<job id>;rp-<repository id>;t-<template id>[;a-<unix time>]
// a- is set on a machine that was warm: when its job was assigned, since its uptime includes the
// wait. A warm machine (cloned and booted, waiting at its mailbox for a job) has no job or runner:
//   orcjo-warm;p-<pool>;t-<template id>
// Assigning a job to a warm machine replaces its tags with job tags. A machine that failed at its job
// may be kept for a while, without a runner, until the time in k- (keep.odin):
//   orcjo-kept;p-<pool>;h-<job handle>;j-<job id>;rp-<repository id>;t-<template id>;k-<unix time>
//
// A template says the same way what it was built for and when:
//   orcjo-template;d-<definition>;b-<unix time>
// A pool that names a definition (`templates = @name`) takes the newest such template on each node,
// so a new build replaces the old one without a change to the configuration.
TAG_JOB :: "orcjo-job"
TAG_WARM :: "orcjo-warm"
TAG_KEPT :: "orcjo-kept"
TAG_TEMPLATE :: "orcjo-template"
TAG_REJECTED :: "orcjo-rejected" // with TAG_TEMPLATE: someone set it aside, pools don't use it (template_trial.odin)

Owned_Vm :: struct {
	provider:  int, // index in Config.providers
	id:        string, // the machine's id in its provider
	node:      string,
	status:    string,
	uptime:    i64,
	pool:      string,
	handle:    string,
	runner_id: i64,
	job_id:    i64, // 0 on VMs made before these tags existed
	repo_id:   i64,
	assigned:  i64, // unix time the job was assigned to a formerly warm VM; 0 if cloned for its job
	warm:      bool, // a warm VM: no handle, runner, job or repository yet
	kept:      bool, // it failed at its job and is kept for a look: it has no runner, and its job may have another machine
	until:     i64, // unix time a kept machine goes
	template:  string, // the id of the template it was cloned from ("" on job VMs made before the tag existed)
}

warm_tags :: proc(pool: string, template: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s;p-%s;t-%s", TAG_WARM, pool, template, allocator = allocator)
}

vm_tags :: proc(pool, handle: string, runner_id, job_id, repo_id: i64, template: string, assigned: i64 = 0, allocator := context.temp_allocator) -> string {
	tags := fmt.tprintf(
		"%s;p-%s;h-%s;r-%d;j-%d;rp-%d;t-%s",
		TAG_JOB,
		pool,
		strings.to_lower(handle, context.temp_allocator),
		runner_id,
		job_id,
		repo_id,
		template,
	)
	if assigned != 0 {
		return fmt.aprintf("%s;a-%d", tags, assigned, allocator = allocator)
	}
	return strings.clone(tags, allocator)
}

kept_tags :: proc(pool, handle: string, job_id, repo_id: i64, template: string, until: i64, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s;p-%s;h-%s;j-%d;rp-%d;t-%s;k-%d", TAG_KEPT, pool, strings.to_lower(handle, context.temp_allocator), job_id, repo_id, template, until, allocator = allocator)
}

// template_tags: the tags of a template built for a definition.
template_tags :: proc(definition: string, built: i64, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s;d-%s;b-%d", TAG_TEMPLATE, definition, built, allocator = allocator)
}

// parse_template_tags reads a template's tags. ok is false for one that was built for no
// definition: a pool can still name it by its id.
parse_template_tags :: proc(tags: string) -> (definition: string, built: i64, ok: bool) {
	tagged := false
	for tag in strings.split(tags, ";", context.temp_allocator) {
		t := strings.trim_space(tag)
		switch {
		case t == TAG_TEMPLATE:
			tagged = true
		case strings.has_prefix(t, "d-"):
			definition = t[2:]
		case strings.has_prefix(t, "b-"):
			if v, iok := strconv.parse_i64(t[2:]); iok {
				built = v
			}
		}
	}
	if !tagged || definition == "" {
		return "", 0, false
	}
	return definition, built, true
}

// has_template_tag: whether a tag string is a template's. Providers that have no templates of their
// own kind (libvirt's are domains like any other) tell them by it.
has_template_tag :: proc(tags: string) -> bool {
	for tag in strings.split(tags, ";", context.temp_allocator) {
		if strings.trim_space(tag) == TAG_TEMPLATE {
			return true
		}
	}
	return false
}

// Template_Ref is a definition named in a pool's `templates`: "@name", or "node:@name" for the
// templates on one node only.
Template_Ref :: struct {
	node: string, // "" for every node
	name: string,
}

// parse_template_ref reads one entry of a pool's `templates`. is_ref says whether it names a
// definition at all; if not, it is a template id in the provider's own syntax.
parse_template_ref :: proc(s: string) -> (ref: Template_Ref, is_ref: bool, ok: bool) {
	switch at := strings.index(s, ":@"); {
	case strings.has_prefix(s, "@"):
		ref.name = s[1:]
	case at > 0:
		ref.node, ref.name = s[:at], s[at + 2:]
	case:
		return {}, false, false
	}
	return ref, true, valid_name(ref.name) && valid_tag_value(ref.node) && !strings.contains(ref.node, ":")
}

// pool_templates is what a pool clones from right now: the templates it names by id, and for each
// definition it names the newest template on each node that nobody set aside. machines is the provider's list. The
// result's strings are the pool's and the list's.
pool_templates :: proc(p: Pool, machines: []Machine) -> []Template {
	out := make([dynamic]Template, 0, len(p.templates) + len(p.named), context.temp_allocator)
	append(&out, ..p.templates)
	add :: proc(out: ^[dynamic]Template, t: Template) {
		for have in out {
			if have == t {
				return
			}
		}
		append(out, t)
	}
	for ref in p.named {
		newest := make(map[string]int, 4, context.temp_allocator) // node -> index in machines
		for m, i in machines {
			name, built := template_of(m) or_continue
			if template_rejected(m.tags) || name != ref.name || (ref.node != "" && ref.node != m.node) {
				continue
			}
			if j, found := newest[m.node]; found {
				_, other, _ := template_of(machines[j])
				// On a tie the later one in the list: any rule does, as long as it is the same every time.
				if built < other {
					continue
				}
			}
			newest[m.node] = i
		}
		// In the list's order, so that the result is the same every tick.
		for m, i in machines {
			if j, found := newest[m.node]; found && j == i {
				add(&out, Template{node = m.node, id = m.id})
			}
		}
	}
	return out[:]
}

// template_of: the definition a listed machine is a finished template of, and when it was built.
template_of :: proc(m: Machine) -> (definition: string, built: i64, ok: bool) {
	if !m.template {
		return "", 0, false
	}
	return parse_template_tags(m.tags)
}

// job_age: how long a job VM has been working on its job, in seconds.
job_age :: proc(o: Owned_Vm, now_unix: i64) -> i64 {
	if o.assigned != 0 {
		return max(0, now_unix - o.assigned)
	}
	return o.uptime
}

// parse_owned returns ok=false for machines that are not OrcJo's job, warm or kept machines. One
// tagged in two ways (which OrcJo never does) counts as a job machine, the case that destroys nothing
// by mistake. provider is the index of the provider that listed m.
parse_owned :: proc(m: Machine, provider: int = 0) -> (o: Owned_Vm, ok: bool) {
	if m.template {
		return {}, false
	}
	is_job, is_warm, is_kept := false, false, false
	for tag in strings.split(m.tags, ";", context.temp_allocator) {
		t := strings.trim_space(tag)
		switch {
		case t == TAG_JOB:
			is_job = true
		case t == TAG_WARM:
			is_warm = true
		case t == TAG_KEPT:
			is_kept = true
		case strings.has_prefix(t, "k-"):
			if v, iok := strconv.parse_i64(t[2:]); iok {
				o.until = v
			}
		case strings.has_prefix(t, "a-"):
			if v, iok := strconv.parse_i64(t[2:]); iok {
				o.assigned = v
			}
		case strings.has_prefix(t, "t-"):
			o.template = t[2:]
		case strings.has_prefix(t, "p-"):
			o.pool = t[2:]
		case strings.has_prefix(t, "h-"):
			o.handle = t[2:]
		case strings.has_prefix(t, "r-"):
			if id, iok := strconv.parse_i64(t[2:]); iok {
				o.runner_id = id
			}
		case strings.has_prefix(t, "j-"):
			if id, iok := strconv.parse_i64(t[2:]); iok {
				o.job_id = id
			}
		case strings.has_prefix(t, "rp-"):
			if id, iok := strconv.parse_i64(t[3:]); iok {
				o.repo_id = id
			}
		}
	}
	if !is_job && !is_warm && !is_kept {
		return {}, false
	}
	o.kept = is_kept && !is_job
	o.warm = !is_job && !is_kept
	o.provider = provider
	o.id = m.id
	o.node = m.node
	o.status = m.status
	o.uptime = m.uptime
	return o, true
}

// pool_matches: a job can run in a pool if every runs-on label is one the pool serves.
pool_matches :: proc(pool: Pool, runs_on: []string) -> bool {
	if len(runs_on) == 0 {
		return false
	}
	outer: for want in runs_on {
		for have in pool.labels {
			if want == have {
				continue outer
			}
		}
		return false
	}
	return true
}

// Scoped_Job: a waiting job and every scope whose list had it (a repository's job is in the
// lists of the repository, its owner and the whole instance).
Scoped_Job :: struct {
	using job: Fj_Job,
	key:       string, // the handle in lower case, as in tags
	scopes:    [dynamic]string,
}

// merge_jobs makes one entry per waiting job from the per-scope lists, oldest first. Forgejo lists
// the newest first, and in that order a steady flow of new jobs keeps the old ones waiting.
merge_jobs :: proc(lists: []Scope_Jobs) -> []Scoped_Job {
	out := make([dynamic]Scoped_Job, 0, 16, context.temp_allocator)
	index := make(map[string]int, 16, context.temp_allocator)
	for sj in lists {
		for job in sj.jobs {
			if job.status != "waiting" || job.handle == "" {
				continue
			}
			key := strings.to_lower(job.handle, context.temp_allocator)
			i, seen := index[key]
			if !seen {
				i = len(out)
				index[key] = i
				append(&out, Scoped_Job{job = job, key = key, scopes = make([dynamic]string, 0, 2, context.temp_allocator)})
			}
			append(&out[i].scopes, sj.scope)
		}
	}
	slice.sort_by(out[:], proc(a, b: Scoped_Job) -> bool {return a.id < b.id})
	return out[:]
}

// find_pools returns the pools that can run a job, in the order to try them: by priority and name
// (as pools are sorted), with the ones in failing last.
find_pools :: proc(pools: []Pool, scopes, runs_on: []string, failing: map[string]bool) -> []int {
	out := make([dynamic]int, 0, len(pools), context.temp_allocator)
	for last in ([2]bool{false, true}) {
		for p, i in pools {
			if failing[p.name] == last && slice.contains(scopes, p.scope) && pool_matches(p, runs_on) {
				append(&out, i)
			}
		}
	}
	return out[:]
}

UNSERVED_MAX :: 100 // jobs no pool can run that OrcJo looks at, at most

// limit_unserved leaves out the jobs no pool can run beyond the first UNSERVED_MAX, and says how many
// those are. They are only listed for people, and there may be thousands, for other runners.
limit_unserved :: proc(pools: []Pool, jobs: []Scoped_Job) -> (kept: []Scoped_Job, left_out: int) {
	out := make([dynamic]Scoped_Job, 0, len(jobs), context.temp_allocator)
	unserved := 0
	for j in jobs {
		if len(find_pools(pools, j.scopes[:], j.runs_on, nil)) == 0 {
			if unserved == UNSERVED_MAX {
				left_out += 1
				continue
			}
			unserved += 1
		}
		append(&out, j)
	}
	return out[:], left_out
}

// no_pool_reason says why find_pools finds no pool for a job.
no_pool_reason :: proc(pools: []Pool, scopes, runs_on: []string) -> string {
	if len(runs_on) == 0 {
		return "it asks for no label"
	}
	missing := make([dynamic]string, 0, len(runs_on), context.temp_allocator)
	labels: for l in runs_on {
		for p in pools {
			if slice.contains(scopes, p.scope) && slice.contains(p.labels, l) {
				continue labels
			}
		}
		append(&missing, l)
	}
	if len(missing) == 0 {
		return "no pool has all its labels together"
	}
	return fmt.tprintf("no pool for it has the label%s %s", "s" if len(missing) > 1 else "", strings.join(missing[:], ", ", context.temp_allocator))
}

// not_paused leaves out the pools that are paused.
not_paused :: proc(pools: []Pool, list: []int, paused: map[string]bool) -> []int {
	out := make([dynamic]int, 0, len(list), context.temp_allocator)
	for i in list {
		if !paused[pools[i].name] {
			append(&out, i)
		}
	}
	return out[:]
}

// repo_allowed: whether a pool's repos list covers a repository ("owner/name"; Forgejo ignores
// case in both). An empty list covers every repository in the pool's scope.
repo_allowed :: proc(repos: []string, full_name: string) -> bool {
	if len(repos) == 0 {
		return true
	}
	owner, _, name := strings.partition(full_name, "/")
	if owner == "" || name == "" {
		return false
	}
	for r in repos {
		o, _, n := strings.partition(r, "/")
		if strings.equal_fold(o, owner) && (n == "*" || strings.equal_fold(n, name)) {
			return true
		}
	}
	return false
}

pool_by_name :: proc(pools: []Pool, name: string) -> (^Pool, bool) {
	for &p in pools {
		if p.name == name {
			return &p, true
		}
	}
	return nil, false
}

// pick_template chooses the online node (among the pool's templates) with the most free memory;
// on a tie, the template listed first. A node can be below zero, and still is one: more was counted
// against it than it has, or what it has is not known (a provider without nodes).
pick_template :: proc(pool: Pool, nodes: []Node) -> (t: Template, ok: bool) {
	best_free: i64
	for tpl in pool.templates {
		for n in nodes {
			if n.name == tpl.node && n.online {
				free := n.maxmem - n.mem
				if !ok || free > best_free {
					best_free = free
					t = tpl
					ok = true
				}
			}
		}
	}
	return
}

// reserve_template_mem counts a clone of tpl against its node's memory, so the next job picked
// in the same poll sees that node as fuller (the new machine uses no memory until it boots).
// machines is the provider's list, which includes its templates.
reserve_template_mem :: proc(nodes: []Node, tpl: Template, machines: []Machine) {
	for m in machines {
		if m.id == tpl.id && m.node == tpl.node {
			for &n in nodes {
				if n.name == tpl.node {
					n.mem += m.mem
				}
			}
			return
		}
	}
}

// vm_name: PVE uses it as the guest hostname, so only [a-z0-9-].
vm_name :: proc(pool, id: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("orcjo-%s-%s", pool, id, allocator = allocator)
}

// The mailbox: OrcJo writes the token first, then job.json (the trigger), via the guest agent.
Mailbox :: struct {
	token_path: string,
	job_path:   string,
}

mailbox_for :: proc(kind: Os_Kind) -> Mailbox {
	switch kind {
	case .Windows:
		return {token_path = `C:\orcjo\token`, job_path = `C:\orcjo\job.json`}
	case .Linux:
		return {token_path = "/run/orcjo/token", job_path = "/run/orcjo/job.json"}
	}
	unreachable()
}

Job_Message :: struct {
	url:    string,
	uuid:   string,
	label:  string, // first runs-on label (what the Windows bootstrap reads)
	labels: []string, // every runs-on label
	handle: string,
	cache_url: string `json:"cache_url,omitempty"`, // the job's own address at the cache server (cache.odin)
}

job_message_json :: proc(url, uuid, handle: string, runs_on: []string, cache_url := "", allocator := context.temp_allocator) -> string {
	msg := Job_Message{url = url, uuid = uuid, label = runs_on[0], labels = runs_on, handle = handle, cache_url = cache_url}
	data, err := json.marshal(msg, allocator = allocator)
	assert(err == nil)
	return string(data)
}

RUNNER_DESC_PREFIX :: "orcjo:"

// runner_handle extracts the job handle from an OrcJo runner's description ("orcjo:<handle>").
runner_handle :: proc(r: Fj_Runner) -> (handle: string, ok: bool) {
	if !r.ephemeral || !strings.has_prefix(r.description, RUNNER_DESC_PREFIX) {
		return "", false
	}
	return r.description[len(RUNNER_DESC_PREFIX):], true
}

// IDLE_GRACE: how long a job VM's runner may sit idle after its job left the waiting list.
// Measured on Forgejo 17: a runner running a job is "active" throughout, even in a step that
// prints nothing for minutes (its status reports keep it so), while `one-job --handle --wait`
// for a job that was cancelled before it started polls forever and shows "idle".
IDLE_GRACE :: 60 * time.Second

// GONE_GRACE: how long a job VM may go on running after its runner is gone. Forgejo deletes the
// ephemeral runner when its job ends, and the VM then powers itself off, which takes Windows the
// longest.
GONE_GRACE :: 60 * time.Second

// Vm_Facts is what reap knows about a running job VM this tick.
Vm_Facts :: struct {
	uptime:         i64, // seconds on its job (job_age)
	jobs_known:     bool, // the waiting-job list of its scope could be read
	job_waiting:    bool, // its job is in that list as waiting (no runner has taken it)
	job_running:    bool, // its job is in that list as running
	runner_checked: bool, // the runner was looked up; the next three are only set if so
	runner_found:   bool,
	runner_status:  string, // "active", "idle" or "offline"
	idle_for:       time.Duration, // how long the runner has been idle in a row with its job gone
	gone_for:       time.Duration, // how long the runner has been gone
	job_status:     string, // from Forgejo when the runner is idle with its job gone, or has been gone for GONE_GRACE; "" if unknown
}

// job_over: a job in one of these states will never be run by anyone.
job_over :: proc(status: string) -> bool {
	switch status {
	case "success", "failure", "cancelled", "skipped":
		return true
	}
	return false
}

// End_Kind: why a job machine was removed. The values are names in the history database and in
// /metrics (end_kind_names), so keep those.
End_Kind :: enum {
	None, // keep it
	Finished,
	Cancelled, // its job was over before a runner took it
	Idle, // its runner had no job
	Not_Taken,
	Runner_Gone,
	Offline,
	Max_Lifetime,
	Pool_Gone,
	Removed, // by someone in the web interface
}

@(rodata)
end_kind_names := [End_Kind]string {
	.None         = "",
	.Finished     = "finished",
	.Cancelled    = "cancelled",
	.Idle         = "idle",
	.Not_Taken    = "not_taken",
	.Runner_Gone  = "runner_gone",
	.Offline      = "offline",
	.Max_Lifetime = "max_lifetime",
	.Pool_Gone    = "pool_gone",
	.Removed      = "removed",
}

// stuck_reason says why a running job VM should be destroyed, or .None to keep it.
stuck_reason :: proc(p: Pool, f: Vm_Facts) -> (kind: End_Kind, reason: string) {
	past_assign := f.uptime > i64(p.assign_timeout)
	switch {
	case f.uptime > i64(p.max_lifetime):
		return .Max_Lifetime, fmt.tprintf("exceeded max_lifetime (%ds)", p.max_lifetime)
	case f.jobs_known && f.job_waiting:
		if past_assign {
			return .Not_Taken, fmt.tprintf("job not taken within assign_timeout (%ds)", p.assign_timeout)
		}
	case !f.runner_checked:
	case !f.runner_found:
		if past_assign && f.gone_for >= GONE_GRACE {
			if job_over(f.job_status) {
				return .Finished, fmt.tprintf("finished (job %s), but the VM did not power off within %.0fs", f.job_status, time.duration_seconds(f.gone_for))
			}
			return .Runner_Gone, "runner gone but VM still running"
		}
	case f.runner_status == "offline":
		// While Forgejo says that the job runs, the runner may only have been out of touch, for
		// example while Forgejo restarted. If it is dead, Forgejo fails the job after a while.
		if past_assign && !f.job_running {
			return .Offline, "runner offline"
		}
	case f.runner_status == "idle" && f.jobs_known && !f.job_waiting && job_over(f.job_status):
		return .Cancelled, fmt.tprintf("job %s before its runner took it", f.job_status)
	case f.runner_status == "idle" && f.jobs_known && !f.job_waiting && f.idle_for >= IDLE_GRACE:
		return .Idle, fmt.tprintf("job no longer waiting and runner idle for %.0fs (cancelled, or taken by another runner)", time.duration_seconds(f.idle_for))
	}
	return .None, ""
}

// Pool_Trouble: machines of a pool that started but did not get to work on their job, with none in
// between that did. Whatever is wrong is then hardly the job's fault, and the next job's machine would
// end the same way: so the pool makes no new ones for a while.
Pool_Trouble :: struct {
	failures: int,
	since:    time.Time, // the first of them
	last:     time.Time,
	until:    time.Time, // no new machine before this; {} after the first failure, which may be chance
}

POOL_HOLD_FIRST :: time.Minute
POOL_HOLD_MAX :: 15 * time.Minute
POOL_TROUBLE_FORGET :: time.Hour // without a failure for so long; a job may be too short to be seen running

// trouble_add counts a failure. Machines that were started together also fail together, so what
// fails while the pool is held back already counts for nothing.
trouble_add :: proc(t: ^Pool_Trouble, now: time.Time) {
	t.last = now
	if time.diff(now, t.until) > 0 {
		return
	}
	if t.failures == 0 {
		t.since = now
	}
	t.failures += 1
	if t.failures > 1 {
		hold := POOL_HOLD_FIRST
		for _ in 2 ..< t.failures {
			hold = min(hold * 2, POOL_HOLD_MAX)
		}
		t.until = time.time_add(now, hold)
	}
}

// trouble_over: whether a machine whose job runs shows that the pool works again. One that started
// before the trouble says nothing. age: its job_age.
trouble_over :: proc(t: Pool_Trouble, age: i64, now: time.Time) -> bool {
	return time.diff(t.since, time.time_add(now, -time.Duration(age) * time.Second)) > 0
}

// warm_stale_reason says why a warm VM should be destroyed without looking inside it, or "".
// The caller handles pools that are gone and VMs above the pool's warm count.
warm_stale_reason :: proc(p: Pool, o: Owned_Vm) -> string {
	if o.status == "stopped" {
		return "stopped"
	}
	tpl_ok := false
	for t in p.templates {
		if t.id == o.template && t.node == o.node {
			tpl_ok = true
		}
	}
	if !tpl_ok {
		return fmt.tprintf("template %s%s is no longer one of the pool's templates", o.template, on_node(o.node))
	}
	if o.uptime > i64(p.warm_max_age) {
		return fmt.tprintf("older than warm_max_age (%ds)", p.warm_max_age)
	}
	return ""
}

// warm_order sorts warm VMs so the one that has been up longest comes first: jobs take from the
// front, and VMs above the pool's warm count are dropped from the back.
warm_order :: proc(vms: []Owned_Vm) {
	slice.sort_by(vms, proc(a, b: Owned_Vm) -> bool {
		if a.uptime != b.uptime {
			return a.uptime > b.uptime
		}
		if len(a.id) != len(b.id) {
			return len(a.id) < len(b.id) // numeric ids (PVE VMIDs) in numeric order
		}
		return a.id < b.id
	})
}

// warm_refills: how many warm VMs to start cloning for a pool now, given how many it has (or is
// making) and how many VMs count against its max.
warm_refills :: proc(p: Pool, have, in_use: int) -> int {
	return max(0, min(p.warm - have, p.max - in_use))
}
