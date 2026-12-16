package orcjo

// Pure helpers: VM ownership tags, label matching, node choice, mailbox payloads.

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

// A job VM carries its whole state in its PVE tags, so OrcJo can restart at any time:
//   orcjo-job;p-<pool>;h-<job handle>;r-<runner id>
TAG_JOB :: "orcjo-job"

Owned_Vm :: struct {
	vmid:      int,
	node:      string,
	status:    string,
	uptime:    i64,
	pool:      string,
	handle:    string,
	runner_id: i64,
	job_id:    i64, // 0 on VMs made before these tags existed
	repo_id:   i64,
}

vm_tags :: proc(pool, handle: string, runner_id, job_id, repo_id: i64, allocator := context.temp_allocator) -> string {
	return fmt.aprintf(
		"%s;p-%s;h-%s;r-%d;j-%d;rp-%d",
		TAG_JOB,
		pool,
		strings.to_lower(handle, context.temp_allocator),
		runner_id,
		job_id,
		repo_id,
		allocator = allocator,
	)
}

// parse_owned returns ok=false for VMs that are not OrcJo job VMs.
parse_owned :: proc(vm: Pve_Vm) -> (o: Owned_Vm, ok: bool) {
	if vm.type != "qemu" || vm.template != 0 {
		return {}, false
	}
	is_job := false
	for tag in strings.split(vm.tags, ";", context.temp_allocator) {
		t := strings.trim_space(tag)
		switch {
		case t == TAG_JOB:
			is_job = true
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
	if !is_job {
		return {}, false
	}
	o.vmid = vm.vmid
	o.node = vm.node
	o.status = vm.status
	o.uptime = vm.uptime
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

find_pool :: proc(pools: []Pool, scope: string, runs_on: []string) -> (idx: int, ok: bool) {
	for p, i in pools {
		if p.scope == scope && pool_matches(p, runs_on) {
			return i, true
		}
	}
	return -1, false
}

pool_by_name :: proc(pools: []Pool, name: string) -> (^Pool, bool) {
	for &p in pools {
		if p.name == name {
			return &p, true
		}
	}
	return nil, false
}

// pick_template chooses the online node (among the pool's templates) with the most free memory.
pick_template :: proc(pool: Pool, nodes: []Pve_Node) -> (t: Template, ok: bool) {
	best_free: i64 = -1
	for tpl in pool.templates {
		for n in nodes {
			if n.node == tpl.node && n.status == "online" {
				free := n.maxmem - n.mem
				if free > best_free {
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
// in the same poll sees that node as fuller (the new VM uses no memory until it boots).
reserve_template_mem :: proc(nodes: []Pve_Node, tpl: Template, vms: []Pve_Vm) {
	for vm in vms {
		if vm.vmid == tpl.vmid && vm.node == tpl.node {
			for &n in nodes {
				if n.node == tpl.node {
					n.mem += vm.maxmem
				}
			}
			return
		}
	}
}

// vm_name: PVE uses it as the guest hostname, so only [a-z0-9-].
vm_name :: proc(pool: string, vmid: int, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("orcjo-%s-%d", pool, vmid, allocator = allocator)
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
}

job_message_json :: proc(url, uuid, handle: string, runs_on: []string, allocator := context.temp_allocator) -> string {
	msg := Job_Message{url = url, uuid = uuid, label = runs_on[0], labels = runs_on, handle = handle}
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

// Vm_Facts is what reap knows about a running job VM this tick.
Vm_Facts :: struct {
	uptime:         i64, // seconds
	jobs_known:     bool, // the waiting-job list of its scope could be read
	job_waiting:    bool, // its job is in that list (no runner has taken it)
	runner_checked: bool, // the runner was looked up; the next three are only set if so
	runner_found:   bool,
	runner_status:  string, // "active", "idle" or "offline"
	idle_for:       time.Duration, // how long the runner has been idle in a row with its job gone
	job_status:     string, // from Forgejo when the runner is idle with its job gone; "" if unknown
}

// job_over: a job in one of these states will never be run by anyone.
job_over :: proc(status: string) -> bool {
	switch status {
	case "success", "failure", "cancelled", "skipped":
		return true
	}
	return false
}

// stuck_reason says why a running job VM should be destroyed, or "" to keep it.
stuck_reason :: proc(p: Pool, f: Vm_Facts) -> string {
	past_assign := f.uptime > i64(p.assign_timeout)
	switch {
	case f.uptime > i64(p.max_lifetime):
		return fmt.tprintf("exceeded max_lifetime (%ds)", p.max_lifetime)
	case f.jobs_known && f.job_waiting:
		if past_assign {
			return fmt.tprintf("job not taken within assign_timeout (%ds)", p.assign_timeout)
		}
	case !f.runner_checked:
	case !f.runner_found:
		if past_assign {
			return "runner gone but VM still running"
		}
	case f.runner_status == "offline":
		if past_assign {
			return "runner offline"
		}
	case f.runner_status == "idle" && f.jobs_known && !f.job_waiting && job_over(f.job_status):
		return fmt.tprintf("job %s before its runner took it", f.job_status)
	case f.runner_status == "idle" && f.jobs_known && !f.job_waiting && f.idle_for >= IDLE_GRACE:
		return fmt.tprintf("job no longer waiting and runner idle for %.0fs (cancelled, or taken by another runner)", time.duration_seconds(f.idle_for))
	}
	return ""
}
