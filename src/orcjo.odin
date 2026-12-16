package orcjo

// OrcJo: ephemeral Forgejo Actions runners on Proxmox VE.
//
// Every poll interval it:
//   1. lists its job VMs (PVE tags carry pool, job handle and runner id) and reaps the finished,
//      stuck or expired ones (destroy VM, delete runner);
//   2. lists waiting jobs per Forgejo scope, matches each to a pool by its runs-on labels, and
//      starts a launch thread: ephemeral runner -> linked clone -> boot -> mailbox delivery
//      (token + job.json through the QEMU guest agent). The guest runs `forgejo-runner one-job
//      --handle` and powers off, which the next reap sees.
//   3. now and then, deletes OrcJo runners that no VM or launch refers to.
// It keeps no state of its own besides in-flight launches, so it can be restarted at any time.

import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

Launch :: struct {
	pool:      string,
	runner_id: i64,
	vmid:      int,
}

Daemon :: struct {
	cfg:       Config,
	pve:       Pve,
	fj:        Forgejo,
	mu:        sync.Mutex, // guards launching
	launching: map[string]Launch, // job handle -> in-flight launch (keys heap-owned)
	backoff:   map[string]time.Time, // job handle -> no new launch before this time (guarded by mu; keys heap-owned)
	idle_since: map[int]time.Time, // job VM -> when its runner was first seen idle with its job gone (main thread only)
	repo_names: map[i64]string, // repository ID -> "owner/name" (main thread only; values heap-owned)
	clone_mu:  sync.Mutex, // serializes nextid + clone (nextid is not a reservation)
	tick:      int,
}

Scope_Jobs :: struct {
	scope: string,
	jobs:  []Fj_Job,
	ok:    bool, // false if listing failed: then nothing is known about this scope's jobs
}

g_logger: log.Logger

SWEEP_EVERY :: 12 // ticks between orphan-runner sweeps
RETRY_BACKOFF :: 60 * time.Second // after a failed launch, wait this long before retrying the job

main :: proc() {
	config_path := "orcjo.ini"
	env_file := ""
	once := false
	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		switch args[i] {
		case "-c", "--config":
			i += 1
			if i < len(args) {config_path = args[i]}
		case "--env-file":
			i += 1
			if i < len(args) {env_file = args[i]}
		case "--once":
			once = true
		case "-h", "--help":
			fmt.println("usage: orcjo [-c orcjo.ini] [--env-file .env] [--once]")
			return
		case:
			fmt.eprintfln("orcjo: unknown argument %q", args[i])
			os.exit(2)
		}
	}

	if env_file != "" {
		if err := load_env_file(env_file); err != "" {
			fmt.eprintln("orcjo:", err)
			os.exit(1)
		}
	}
	src, rerr := os.read_entire_file_from_path(config_path, context.allocator)
	if rerr != nil {
		fmt.eprintfln("orcjo: cannot read config %s", config_path)
		os.exit(1)
	}
	getenv :: proc(key: string) -> string {return os.get_env(key, context.temp_allocator)}
	cfg, cerr := config_load(string(src), getenv)
	if cerr != "" {
		fmt.eprintln("orcjo:", cerr)
		os.exit(1)
	}

	level := log.Level.Info
	switch cfg.log_level {
	case "debug": level = .Debug
	case "warning": level = .Warning
	case "error": level = .Error
	}
	g_logger = log.create_console_logger(level, {.Level, .Time, .Short_File_Path, .Line, .Terminal_Color})
	context.logger = g_logger

	if !http_init() {
		log.fatal("curl_global_init failed")
		os.exit(1)
	}

	d := new(Daemon)
	d.cfg = cfg
	d.pve = pve_make(cfg.pve_urls, cfg.pve_token_id, cfg.pve_secret, cfg.pve_resolve)
	d.fj = forgejo_make(cfg.forgejo_url, cfg.forgejo_token)
	d.launching = make(map[string]Launch)
	d.backoff = make(map[string]time.Time)
	d.idle_since = make(map[int]time.Time)
	d.repo_names = make(map[i64]string)

	log.infof("proxmox endpoints: %v", cfg.pve_urls)
	for p in cfg.pools {
		log.infof("pool %s: os=%v scope=%s labels=%v templates=%v max=%d", p.name, p.os, p.scope, p.labels, p.templates, p.max)
	}
	log.infof("orcjo started; polling every %ds", cfg.poll_interval)

	for {
		start := time.now()
		run_tick(d)
		free_all(context.temp_allocator)
		if once {
			wait_for_launches(d)
			return
		}
		elapsed := time.since(start)
		interval := time.Duration(cfg.poll_interval) * time.Second
		if elapsed < interval {
			time.sleep(interval - elapsed)
		}
	}
}

wait_for_launches :: proc(d: ^Daemon) {
	for {
		sync.mutex_lock(&d.mu)
		n := len(d.launching)
		sync.mutex_unlock(&d.mu)
		if n == 0 {
			return
		}
		time.sleep(500 * time.Millisecond)
	}
}

run_tick :: proc(d: ^Daemon) {
	d.tick += 1
	vms, err := pve_vms(d.pve)
	if err != "" {
		log.errorf("listing VMs: %s", err)
		return
	}
	owned := make([dynamic]Owned_Vm, 0, 8, context.temp_allocator)
	for vm in vms {
		if o, ok := parse_owned(vm); ok {
			append(&owned, o)
		}
	}

	// Snapshot of in-flight launches (their VMs belong to the launch threads) and of backoffs.
	sync.mutex_lock(&d.mu)
	inflight := make(map[string]Launch, len(d.launching), context.temp_allocator)
	for h, l in d.launching {
		inflight[strings.clone(h, context.temp_allocator)] = l
	}
	now := time.now()
	expired := make([dynamic]string, 0, 4, context.temp_allocator)
	for h, t in d.backoff {
		if time.diff(now, t) <= 0 {
			append(&expired, h)
		}
	}
	for h in expired {
		delete_key(&d.backoff, h)
		delete(h)
	}
	backoff := make(map[string]bool, len(d.backoff), context.temp_allocator)
	for h in d.backoff {
		backoff[strings.clone(h, context.temp_allocator)] = true
	}
	sync.mutex_unlock(&d.mu)

	// Waiting jobs, per scope: needed both to spot VMs whose job was never taken and to schedule.
	all_jobs := waiting_jobs(d)
	waiting := make(map[string]bool, 16, context.temp_allocator) // handles still waiting
	scope_ok := make(map[string]bool, len(all_jobs), context.temp_allocator)
	for sj in all_jobs {
		scope_ok[sj.scope] = sj.ok
		for j in sj.jobs {
			waiting[strings.to_lower(j.handle, context.temp_allocator)] = true
		}
	}

	in_use := make(map[string]int, len(d.cfg.pools), context.temp_allocator) // pool -> VMs counting against max
	handles := make(map[string]bool, len(owned), context.temp_allocator)
	for o in owned {
		handles[o.handle] = true
		if o.handle in inflight {
			continue
		}
		if !reap(d, o, waiting, scope_ok) {
			in_use[o.pool] += 1
		}
	}
	for _, l in inflight {
		in_use[l.pool] += 1
	}
	// Forget idle observations of VMs that are gone.
	live_vms := make(map[int]bool, len(owned), context.temp_allocator)
	for o in owned {
		live_vms[o.vmid] = true
	}
	gone := make([dynamic]int, 0, 4, context.temp_allocator)
	for vmid in d.idle_since {
		if vmid not_in live_vms {
			append(&gone, vmid)
		}
	}
	for vmid in gone {
		delete_key(&d.idle_since, vmid)
	}

	schedule(d, all_jobs, inflight, handles, backoff, in_use, vms)

	if d.tick % SWEEP_EVERY == 1 {
		sweep_runners(d)
	}
}

// waiting_jobs lists waiting jobs once per scope, with the union of that scope's pool labels.
waiting_jobs :: proc(d: ^Daemon) -> []Scope_Jobs {
	scopes := make(map[string][dynamic]string, 4, context.temp_allocator)
	for p in d.cfg.pools {
		if p.scope not_in scopes {
			scopes[p.scope] = make([dynamic]string, 0, 8, context.temp_allocator)
		}
		list := &scopes[p.scope]
		for l in p.labels {
			append(list, l)
		}
	}
	out := make([dynamic]Scope_Jobs, 0, len(scopes), context.temp_allocator)
	for scope, labels in scopes {
		jobs, err := fj_waiting_jobs(d.fj, scope, labels[:])
		if err != "" {
			log.errorf("listing jobs (%s): %s", scope, err)
		}
		append(&out, Scope_Jobs{scope = scope, jobs = jobs, ok = err == ""})
	}
	return out[:]
}

// reap destroys a job VM that is done, stuck or too old. Returns true if it was destroyed.
// waiting holds the handles of jobs no runner has taken yet; scope_ok says which scopes' job
// lists could be read this tick. The decision itself is stuck_reason's (model.odin).
reap :: proc(d: ^Daemon, o: Owned_Vm, waiting, scope_ok: map[string]bool) -> bool {
	p, known := pool_by_name(d.cfg.pools, o.pool)
	scope := p.scope if known else "admin"
	reason := ""
	switch {
	case o.status == "stopped":
		reason = "finished (powered off)"
	case !known:
		reason = "pool no longer configured"
	case:
		f := Vm_Facts{uptime = o.uptime, jobs_known = scope_ok[scope], job_waiting = o.handle in waiting}
		// The runner is looked up when its job has left the waiting list (taken, cancelled or
		// done) or when the job list is unknown and the VM is past assign_timeout.
		if (f.jobs_known && !f.job_waiting) || (!f.jobs_known && o.uptime > i64(p.assign_timeout)) {
			r, found, err := fj_get_runner(d.fj, scope, o.runner_id)
			if err != "" {
				log.warnf("vm %d: checking runner %d: %s", o.vmid, o.runner_id, err)
				return false
			}
			f.runner_checked = true
			f.runner_found = found
			f.runner_status = r.status
			if found && r.status == "idle" && f.jobs_known && !f.job_waiting {
				now := time.now()
				since, seen := d.idle_since[o.vmid]
				if !seen {
					d.idle_since[o.vmid] = now
					since = now
				}
				f.idle_for = time.diff(since, now)
				f.job_status = job_status(d, o)
			} else {
				delete_key(&d.idle_since, o.vmid)
			}
		}
		reason = stuck_reason(p^, f)
	}
	if reason == "" {
		return false
	}
	log.infof("vm %d (pool %s, job %s): %s; destroying", o.vmid, o.pool, o.handle, reason)
	destroy_vm(d, o.node, o.vmid, o.status == "running")
	delete_key(&d.idle_since, o.vmid)
	if o.runner_id != 0 {
		if err := fj_delete_runner(d.fj, scope, o.runner_id); err != "" {
			log.warnf("deleting runner %d: %s", o.runner_id, err)
		}
	}
	return true
}

// job_status asks Forgejo for the status of a job VM's job, or "" if that can't be known (a VM
// tagged before job and repository IDs were, or a token without read:repository).
job_status :: proc(d: ^Daemon, o: Owned_Vm) -> string {
	if o.job_id == 0 || o.repo_id == 0 {
		return ""
	}
	repo, cached := d.repo_names[o.repo_id]
	if !cached {
		name, err := fj_repo_name(d.fj, o.repo_id)
		if err != "" {
			log.debugf("vm %d: repository %d: %s", o.vmid, o.repo_id, err)
			return ""
		}
		repo = strings.clone(name)
		d.repo_names[o.repo_id] = repo
	}
	status, err := fj_job_status(d.fj, repo, o.job_id)
	if err != "" {
		log.debugf("vm %d: job %d: %s", o.vmid, o.job_id, err)
		return ""
	}
	return status
}

destroy_vm :: proc(d: ^Daemon, node: string, vmid: int, running: bool) {
	if running {
		if err := pve_stop(d.pve, node, vmid); err != "" {
			log.warnf("vm %d: stop: %s", vmid, err)
		}
	}
	if err := pve_destroy(d.pve, node, vmid); err != "" {
		log.errorf("vm %d: destroy: %s", vmid, err)
	}
}

schedule :: proc(d: ^Daemon, all_jobs: []Scope_Jobs, inflight: map[string]Launch, handles, backoff: map[string]bool, in_use: map[string]int, vms: []Pve_Vm) {
	in_use := in_use
	nodes: []Pve_Node
	nodes_loaded := false
	for sj in all_jobs {
		scope := sj.scope
		for job in sj.jobs {
			if job.status != "waiting" || job.handle == "" {
				continue
			}
			handle := strings.to_lower(job.handle, context.temp_allocator)
			if handle in handles || handle in inflight || handle in backoff {
				continue
			}
			pi, ok := find_pool(d.cfg.pools, scope, job.runs_on)
			if !ok {
				log.debugf("job %d %v: no pool serves all its labels", job.id, job.runs_on)
				continue
			}
			pool := d.cfg.pools[pi]
			if in_use[pool.name] >= pool.max {
				log.debugf("job %d: pool %s is full (%d/%d)", job.id, pool.name, in_use[pool.name], pool.max)
				continue
			}
			if !nodes_loaded {
				nodes_loaded = true
				nerr: string
				if nodes, nerr = pve_nodes(d.pve); nerr != "" {
					log.errorf("listing nodes: %s", nerr)
					return
				}
			}
			tpl, tok := pick_template(pool, nodes)
			if !tok {
				log.warnf("job %d: pool %s has no online node with a template", job.id, pool.name)
				continue
			}
			reserve_template_mem(nodes, tpl, vms)
			in_use[pool.name] += 1
			start_launch(d, job, pi, tpl)
		}
	}
}

Launch_Args :: struct {
	d:       ^Daemon,
	pool:    int,
	tpl:     Template,
	job_id:  i64,
	repo_id: i64,
	handle:  string, // heap
	runs_on: []string, // heap
	html:    string, // heap
}

start_launch :: proc(d: ^Daemon, job: Fj_Job, pool: int, tpl: Template) {
	handle := strings.to_lower(job.handle)
	sync.mutex_lock(&d.mu)
	d.launching[handle] = Launch{pool = d.cfg.pools[pool].name}
	sync.mutex_unlock(&d.mu)

	runs_on := make([]string, len(job.runs_on))
	for l, i in job.runs_on {
		runs_on[i] = strings.clone(l)
	}
	args := new(Launch_Args)
	args^ = Launch_Args{d = d, pool = pool, tpl = tpl, job_id = job.id, repo_id = job.repo_id, handle = handle, runs_on = runs_on, html = strings.clone(job.html_url)}
	log.infof("job %d %v -> pool %s on %s (%s)", job.id, job.runs_on, d.cfg.pools[pool].name, tpl.node, job.html_url)
	thread.create_and_start_with_poly_data(args, launch, self_cleanup = true)
}

// launch runs in its own thread: runner, clone, boot, mailbox. On failure it undoes what it made.
launch :: proc(a: ^Launch_Args) {
	context.logger = g_logger
	d := a.d
	pool := d.cfg.pools[a.pool]
	t0 := time.now()
	elapsed :: proc(t0: time.Time) -> f64 {return time.duration_seconds(time.since(t0))}

	runner: Fj_New_Runner
	vmid := 0
	ok := false
	defer {
		if !ok {
			if vmid != 0 {
				destroy_vm(d, a.tpl.node, vmid, true)
			}
			if runner.id != 0 {
				if err := fj_delete_runner(d.fj, pool.scope, runner.id); err != "" {
					log.warnf("job %d: deleting runner %d: %s", a.job_id, runner.id, err)
				}
			}
		}
		sync.mutex_lock(&d.mu)
		if !ok && a.handle not_in d.backoff {
			d.backoff[strings.clone(a.handle)] = time.time_add(time.now(), RETRY_BACKOFF)
		}
		for k in d.launching {
			if k == a.handle {
				key := k
				delete_key(&d.launching, k)
				delete(key)
				break
			}
		}
		sync.mutex_unlock(&d.mu)
		for l in a.runs_on {delete(l)}
		delete(a.runs_on)
		delete(a.html)
		free(a)
		free_all(context.temp_allocator)
	}

	err: string
	name := fmt.tprintf("orcjo-%s-%s", pool.name, a.handle[:min(8, len(a.handle))])
	if runner, err = fj_create_runner(d.fj, pool.scope, name, strings.concatenate({RUNNER_DESC_PREFIX, a.handle}, context.temp_allocator)); err != "" {
		log.errorf("job %d: creating runner: %s", a.job_id, err)
		return
	}
	sync.mutex_lock(&d.mu)
	if l, found := &d.launching[a.handle]; found {
		l.runner_id = runner.id
	}
	sync.mutex_unlock(&d.mu)

	{
		sync.mutex_lock(&d.clone_mu)
		defer sync.mutex_unlock(&d.clone_mu)
		id: int
		if id, err = pve_nextid(d.pve); err != "" {
			log.errorf("job %d: nextid: %s", a.job_id, err)
			return
		}
		desc := fmt.tprintf("OrcJo job VM\njob: %s\nhandle: %s\nrunner: %d", a.html, a.handle, runner.id)
		if err = pve_clone(d.pve, a.tpl.node, a.tpl.vmid, id, vm_name(pool.name, id), d.cfg.pve_pool, desc); err != "" {
			log.errorf("job %d: clone %d -> %d on %s: %s", a.job_id, a.tpl.vmid, id, a.tpl.node, err)
			// a half-made clone may exist; it has no tags yet, so remove it here
			if _, serr := pve_vm_status(d.pve, a.tpl.node, id); serr == "" {
				vmid = id
			}
			return
		}
		vmid = id
	}
	if err = pve_set_config(d.pve, a.tpl.node, vmid, {"tags", vm_tags(pool.name, a.handle, runner.id, a.job_id, a.repo_id)}); err != "" {
		log.errorf("job %d: tagging vm %d: %s", a.job_id, vmid, err)
		return
	}
	sync.mutex_lock(&d.mu)
	if l, found := &d.launching[a.handle]; found {
		l.vmid = vmid
	}
	sync.mutex_unlock(&d.mu)
	if err = pve_start(d.pve, a.tpl.node, vmid); err != "" {
		log.errorf("job %d: starting vm %d: %s", a.job_id, vmid, err)
		return
	}
	log.infof("job %d: vm %d started on %s (%.1fs)", a.job_id, vmid, a.tpl.node, elapsed(t0))

	boot_deadline := time.time_add(t0, time.Duration(pool.boot_timeout) * time.Second)
	for !pve_agent_ping(d.pve, a.tpl.node, vmid) {
		if time.diff(time.now(), boot_deadline) < 0 {
			log.errorf("job %d: vm %d: guest agent did not answer within %ds", a.job_id, vmid, pool.boot_timeout)
			return
		}
		time.sleep(2 * time.Second)
	}

	// The mailbox directory may appear a moment after the agent (Linux: a systemd RuntimeDirectory).
	mb := mailbox_for(pool.os)
	write_deadline := time.time_add(time.now(), 60 * time.Second)
	for {
		if err = pve_agent_file_write(d.pve, a.tpl.node, vmid, mb.token_path, runner.token); err == "" {
			break
		}
		if time.diff(time.now(), write_deadline) < 0 {
			log.errorf("job %d: vm %d: writing token: %s", a.job_id, vmid, err)
			return
		}
		time.sleep(2 * time.Second)
	}
	msg := job_message_json(d.cfg.forgejo_url, runner.uuid, a.handle, a.runs_on)
	if err = pve_agent_file_write(d.pve, a.tpl.node, vmid, mb.job_path, msg); err != "" {
		log.errorf("job %d: vm %d: writing job.json: %s", a.job_id, vmid, err)
		return
	}
	ok = true
	log.infof("job %d: delivered to vm %d (runner %d) in %.1fs", a.job_id, vmid, runner.id, elapsed(t0))
}

// sweep_runners deletes OrcJo-made ephemeral runners that no VM or launch refers to.
// Order matters: list runners first, then launches, then VMs, so a runner made by a launch that
// finishes in between is still seen (in the launch map, or as a tagged VM).
sweep_runners :: proc(d: ^Daemon) {
	scopes := make(map[string]bool, 4, context.temp_allocator)
	for p in d.cfg.pools {
		scopes[p.scope] = true
	}
	for scope in scopes {
		runners, err := fj_list_runners(d.fj, scope)
		if err != "" {
			log.warnf("sweep: listing runners (%s): %s", scope, err)
			continue
		}
		live := make(map[string]bool, 8, context.temp_allocator)
		sync.mutex_lock(&d.mu)
		for h in d.launching {
			live[strings.clone(h, context.temp_allocator)] = true
		}
		sync.mutex_unlock(&d.mu)
		vms, verr := pve_vms(d.pve)
		if verr != "" {
			log.warnf("sweep: listing VMs: %s", verr)
			return
		}
		for vm in vms {
			if o, ok := parse_owned(vm); ok {
				live[o.handle] = true
			}
		}
		for r in runners {
			handle, mine := runner_handle(r)
			if !mine || strings.to_lower(handle, context.temp_allocator) in live {
				continue
			}
			log.infof("sweep: deleting orphan runner %d (%s, status %s)", r.id, r.name, r.status)
			if derr := fj_delete_runner(d.fj, scope, r.id); derr != "" {
				log.warnf("sweep: deleting runner %d: %s", r.id, derr)
			}
		}
	}
}
