package orcjo

// OrcJo: ephemeral Forgejo Actions runners on Proxmox VE and other providers (provider.odin).
//
// Every poll interval it:
//   1. lists its job VMs on every provider (their tags carry pool, job handle and runner id) and
//      reaps the finished, stuck or expired ones (destroy VM, delete runner);
//   2. lists waiting jobs per Forgejo scope, matches each to a pool by its runs-on labels, and
//      starts a launch thread: ephemeral runner -> clone -> boot -> mailbox delivery (token +
//      job.json through the guest agent). The guest runs `forgejo-runner one-job --handle` and
//      powers off, which the next reap sees.
//   3. keeps each pool's warm VMs (cloned, booted, waiting at the mailbox with no runner) healthy,
//      hands them to jobs before cloning anew, and clones more in the background up to `warm`;
//   4. now and then, deletes OrcJo runners that no VM or launch refers to.
// It keeps no state of its own besides in-flight launches, so it can be restarted at any time. The
// history it writes for the web interface (history.odin) is only ever read by people.

import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

// A machine key names a machine across providers: "<provider name>/<machine id>". The daemon's
// maps that outlive a tick are keyed by it, with heap-owned keys (key_put, key_drop).

Launch :: struct {
	pool:      string,
	runner_id: i64,
	machine:   string, // machine key (heap); set from the start when the launch takes a warm VM
	repo_id:   i64,
}

// Backoff: a job gets no new launch before `until`, since its last one failed.
Backoff :: struct {
	until: time.Time,
	err:   string, // heap
}

Daemon :: struct {
	cfg:       Config,
	file:      Config_File, // where cfg came from
	fj:        Forgejo,
	mu:        sync.Mutex, // guards launching
	launching: map[string]Launch, // job handle -> in-flight launch (keys heap-owned)
	backoff:   map[string]Backoff, // job handle -> its last launch, which failed (guarded by mu; keys heap-owned)
	idle_since: map[string]time.Time, // job VM key -> when its runner was first seen idle with its job gone (main thread only)
	gone_since: map[string]time.Time, // job VM key -> when its runner was first seen to be gone (main thread only)
	repo_names: map[i64]string, // repository ID -> "owner/name" (main thread only; values heap-owned)
	clone_mu:  sync.Mutex, // serializes new_id + create (new_id is not a reservation)
	tick:      int,
	once:      bool, // --once: make no warm VMs
	filling:       map[string]int, // pool -> warm VMs being cloned (guarded by mu; keys are pool names)
	filling_vms:   map[string]bool, // keys of warm VMs being cloned (guarded by mu)
	making:        [dynamic]^Making, // the machines that launches and refills make, for max_memory (guarded by mu)
	warm_backoff:  map[string]time.Time, // pool -> no new warm VM before this time (guarded by mu)
	warm_ready:    map[string]bool, // warm VMs whose guest agent has answered (main thread only)
	handed_out:    map[string]time.Time, // warm VM -> when a job took it (main thread only); see tend_warm
	pool_failed:   map[string]time.Time, // pool -> when a launch on it last failed (guarded by mu; keys are pool names)
	provider_down: []bool, // whether each provider could not be listed last time (main thread only)
	provider_ok_at: []time.Time, // when each provider was last listed (main thread only)
	shared:        ^Shared_Snapshot, // what the web interface shows; nil if it is off
	view:          Tick_View, // what this tick saw, for shared (main thread only)
	forgejo_ok_at: time.Time, // when Forgejo last listed the waiting jobs of every scope (main thread only)
	history:       ^History, // what happened to jobs, for the web interface; nil if it is off
	first_seen:    map[string]time.Time, // waiting job -> when it was first listed, for history and notifier (main thread only)
	notifier:      ^Notifier, // tells people what needs attention; nil if it is off
	trouble:       map[string]Pool_Trouble, // pools whose machines don't get to work (guarded by mu; keys are pool names)
	address_wait:  time.Duration, // how long a machine that is ready for its job may still lack a network address
	pool_failures: map[string]int, // pool -> launches and warm machines that failed since the last one that worked (guarded by mu; keys are pool names)
	leaving:       map[string]bool, // keys of job VMs whose last words are read before they go (guarded by mu; keys heap-owned); see machine_farewell
	given_up:      map[string]i64, // job VMs that must go but may still be there, with their runners (guarded by mu; keys heap-owned); see give_up
	kept_gone:     map[string]time.Time, // kept machine -> when it was destroyed (main thread only; keys heap-owned); see tend_kept
	kept:          map[string]Kept, // by machine key: failed machines that are kept for a look (guarded by mu; keys heap-owned); see keep.odin
	// Template builds (builds.odin).
	builds:          [dynamic]^Build, // the ones that run (guarded by mu)
	build_failed:    map[string]Build_Failure, // target -> its last build, if that failed (guarded by mu; keys heap-owned)
	build_done:      map[string]Build_Done, // target -> the last template built there (guarded by mu; keys heap-owned)
	build_leftovers: map[string]bool, // machines a build seems to have left behind (main thread only; keys heap-owned)
	remove_failed:   map[string]time.Time, // template key -> when to try again to remove it (main thread only; keys heap-owned)
	removed:         map[string]time.Time, // template key -> when it was removed, for TEMPLATE_GONE_HOLD (main thread only; keys heap-owned)
	zone:            Zone, // the server's time zone, for schedules by the clock (main thread only)
	zone_loaded:     bool,
}

machine_key :: proc(d: ^Daemon, provider: int, id: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({d.cfg.providers[provider].name, "/", id}, allocator)
}

owned_key :: proc(d: ^Daemon, o: Owned_Vm) -> string {
	return machine_key(d, o.provider, o.id)
}

// key_put sets m[key], cloning key to the heap if it is new.
key_put :: proc(m: ^map[string]$V, key: string, v: V) {
	if p, found := &m[key]; found {
		p^ = v
	} else {
		m[strings.clone(key)] = v
	}
}

// key_drop deletes m[key] and frees its heap key.
key_drop :: proc(m: ^map[string]$V, key: string) {
	if key in m {
		k, _ := delete_key(m, key)
		delete(k)
	}
}

// Tick_Provider: what one provider showed this tick.
Tick_Provider :: struct {
	machines: []Machine, // every machine it listed, templates included
	ok:       bool, // listing worked; if not, its pools neither reap nor launch this tick
	err:      string, // why not
	nodes:    Node_Cache,
}

Scope_Jobs :: struct {
	scope: string,
	jobs:  []Fj_Job,
	ok:    bool, // false if listing failed: then nothing is known about this scope's jobs
	err:   string, // why it failed
}

g_logger: log.Logger

SWEEP_EVERY :: 12 // ticks between orphan-runner sweeps
HANDED_OUT_HOLD :: 30 * time.Second // a warm VM a job took is not offered again within this
RETRY_BACKOFF :: 60 * time.Second // after a failed launch, wait this long before retrying the job
CACHE_TRY_TIMEOUT :: 3 // seconds to wait for the cache server before a job starts without it
ADDRESS_WAIT :: 30 * time.Second // see Daemon.address_wait
POOL_FAILED_HOLD :: 5 * time.Minute // after a failed launch, prefer other pools for this long

// VERSION is set by deploy/get-orcjo.sh and deploy/build-release.sh.
VERSION :: #config(ORCJO_VERSION, "dev")

main :: proc() {
	config_path := "orcjo.ini"
	env_file := ""
	once := false
	test_notify := false
	cache_server := false
	check := false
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
		case "--test-notify":
			test_notify = true
		case "--cache-server":
			cache_server = true
		case "--check":
			check = true
		case "-h", "--help":
			fmt.println("usage: orcjo [-c orcjo.ini] [--env-file .env] [--once | --check | --test-notify | --cache-server | --version]")
			return
		case "--version":
			fmt.println("orcjo", VERSION)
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
	getenv := proc(key: string) -> string {return os.get_env(key, context.temp_allocator)}
	if cache_server {
		g_logger = log.create_console_logger(.Info, {.Level, .Time, .Short_File_Path, .Line, .Terminal_Color})
		context.logger = g_logger
		cfg, err := cache_server_config(string(src), getenv)
		if err == "" {
			err = cache_serve(cfg)
		}
		fmt.eprintln("orcjo:", err)
		os.exit(1)
	}
	if test_notify || check {
		// Started by hand, OrcJo lacks the data directory that systemd gives it. This needs none.
		getenv = proc(key: string) -> string {
			v := os.get_env(key, context.temp_allocator)
			return "." if v == "" && key == "STATE_DIRECTORY" else v
		}
	}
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

	if check {
		c: Checks
		check_setup(&c, &cfg, forgejo_make(cfg.forgejo_url, cfg.forgejo_token), normal_text(string(src)))
		good := check_print(&c)
		for &pr in cfg.providers {
			if pr.type.forget != nil {
				pr.type.forget(&pr)
			}
		}
		os.exit(0 if good else 1) // os.exit, so that ssh tunnels end with it
	}
	if test_notify {
		if cfg.notify.url == "" {
			fmt.eprintln("orcjo: the configuration has no [notify] section")
			os.exit(1)
		}
		if err := notify_test(cfg.notify); err != "" {
			fmt.eprintln("orcjo: test message not sent:", err)
			os.exit(1)
		}
		fmt.println("test message sent")
		return
	}

	d := daemon_make(cfg, once)
	// systemd sets INVOCATION_ID, and starts OrcJo again when it ends with EXIT_RESTART.
	d.file = Config_File{path = config_path, text = strings.clone(normal_text(string(src))), editable = config_editable(config_path), supervised = os.get_env("INVOCATION_ID", context.temp_allocator) != ""}
	for w in config_warnings(d.file.text) {
		log.warnf("config: %s", w)
	}

	for pr in cfg.providers {
		log.infof("provider %s: type=%s", pr.name, pr.type.name)
	}
	for p in cfg.pools {
		log.infof("pool %s: provider=%s os=%v scope=%s labels=%v templates=%v definitions=%v max=%d warm=%d", p.name, cfg.providers[p.provider].name, p.os, p.scope, p.labels, p.templates, p.named, p.max, p.warm)
	}
	if !cfg.warm {
		log.infof("warm VMs are off ([orcjo] warm = off)")
	}
	if cfg.web.enabled && !once {
		web_start(d)
	}
	if cfg.notify.url != "" && !once {
		d.notifier = notifier_make(cfg.notify)
		notify_start(d.notifier)
		log.infof("notifications are on (format %s)", notify_format_names[cfg.notify.format])
	}
	log.infof("orcjo %s started; polling every %ds", VERSION, cfg.poll_interval)

	for {
		start := time.now()
		run_tick(d)
		free_all(context.temp_allocator)
		if once {
			wait_for_launches(d)
			return
		}
		for {
			restart_if_due(d)
			rest := time.Duration(cfg.poll_interval) * time.Second - time.since(start)
			if rest <= 0 {
				break
			}
			time.sleep(min(rest, time.Second))
		}
	}
}

// restart_wanted: whether the web interface asked for a restart. From then on no launch or refill
// starts.
restart_wanted :: proc(d: ^Daemon) -> bool {
	return restart_asked_at(d) != {}
}

@(private = "file")
restart_asked_at :: proc(d: ^Daemon) -> time.Time {
	if d.shared == nil {
		return {}
	}
	sync.guard(&d.shared.mu)
	return d.shared.restart_at
}

// restart_due: whether the restart can happen now: nothing is being made (a launch cut off halfway
// would leave its job waiting for assign_timeout), and the browser has had its answer.
restart_due :: proc(d: ^Daemon) -> bool {
	asked := restart_asked_at(d)
	if asked == {} || time.since(asked) < time.Second {
		return false
	}
	sync.guard(&d.mu)
	making := len(d.launching) + len(d.leaving) + builds_running(d)
	for _, n in d.filling {
		making += n
	}
	return making == 0
}

@(private = "file")
restart_if_due :: proc(d: ^Daemon) {
	if !restart_due(d) {
		return
	}
	if d.history != nil {
		if err := write_events(d.history); err != "" {
			log.errorf("history: %s", err)
		}
	}
	log.info("restarting, as the web interface asked")
	os.exit(EXIT_RESTART)
}

daemon_make :: proc(cfg: Config, once: bool) -> ^Daemon {
	d := new(Daemon)
	d.cfg = cfg
	d.fj = forgejo_make(cfg.forgejo_url, cfg.forgejo_token)
	d.launching = make(map[string]Launch)
	d.backoff = make(map[string]Backoff)
	d.idle_since = make(map[string]time.Time)
	d.gone_since = make(map[string]time.Time)
	d.repo_names = make(map[i64]string)
	d.filling = make(map[string]int)
	d.filling_vms = make(map[string]bool)
	d.warm_backoff = make(map[string]time.Time)
	d.warm_ready = make(map[string]bool)
	d.handed_out = make(map[string]time.Time)
	d.first_seen = make(map[string]time.Time)
	d.pool_failed = make(map[string]time.Time)
	d.pool_failures = make(map[string]int)
	d.trouble = make(map[string]Pool_Trouble)
	d.address_wait = ADDRESS_WAIT
	d.leaving = make(map[string]bool)
	d.given_up = make(map[string]i64)
	d.kept_gone = make(map[string]time.Time)
	d.kept = make(map[string]Kept)
	d.build_failed = make(map[string]Build_Failure)
	d.build_done = make(map[string]Build_Done)
	d.build_leftovers = make(map[string]bool)
	d.remove_failed = make(map[string]time.Time)
	d.removed = make(map[string]time.Time)
	d.provider_down = make([]bool, len(cfg.providers))
	d.provider_ok_at = make([]time.Time, len(cfg.providers))
	d.once = once
	return d
}

wait_for_launches :: proc(d: ^Daemon) {
	for {
		sync.mutex_lock(&d.mu)
		n := len(d.launching) + len(d.leaving)
		sync.mutex_unlock(&d.mu)
		if n == 0 {
			return
		}
		time.sleep(500 * time.Millisecond)
	}
}

run_tick :: proc(d: ^Daemon) {
	d.tick += 1
	tp := make([]Tick_Provider, len(d.cfg.providers), context.temp_allocator)
	d.view = Tick_View{start = time.now(), providers = tp, destroyed = make(map[string]bool, 8, context.temp_allocator), why = make(map[string]string, 8, context.temp_allocator), paused = paused_now(d), warm_off = warm_off_now(d)}
	defer {
		history_tick(d, &d.view)
		notify_tick(d, &d.view)
		publish(d, &d.view)
		d.view = {} // its memory goes with the temp allocator
	}
	// Snapshot of in-flight launches (their VMs belong to the launch threads), of backoffs and of
	// warm VMs being cloned. It is taken before listing VMs, so every VM a launch or refill is
	// working on is known as such, even if the launch or refill ends before the list comes back:
	// a refill tags its VM before starting it, and a launch re-tags a warm VM.
	sync.mutex_lock(&d.mu)
	inflight := make(map[string]Launch, len(d.launching), context.temp_allocator)
	for h, l in d.launching {
		c := l
		c.machine = strings.clone(l.machine, context.temp_allocator)
		inflight[strings.clone(h, context.temp_allocator)] = c
	}
	now := time.now()
	expired := make([dynamic]string, 0, 4, context.temp_allocator)
	for h, b in d.backoff {
		if time.diff(now, b.until) <= 0 {
			append(&expired, h)
		}
	}
	for h in expired {
		_, b := delete_key(&d.backoff, h)
		delete(b.err)
		delete(h)
	}
	backoff := make(map[string]bool, len(d.backoff), context.temp_allocator)
	for h in d.backoff {
		backoff[strings.clone(h, context.temp_allocator)] = true
	}
	clear(&expired)
	for pool, tr in d.trouble {
		if time.diff(tr.last, now) > POOL_TROUBLE_FORGET {
			append(&expired, pool)
		}
	}
	for pool in expired {
		delete_key(&d.trouble, pool)
	}
	filling := make(map[string]int, len(d.filling), context.temp_allocator)
	for k, v in d.filling {
		filling[k] = v
	}
	filling_vms := make(map[string]bool, len(d.filling_vms), context.temp_allocator)
	for k in d.filling_vms {
		filling_vms[strings.clone(k, context.temp_allocator)] = true
	}
	d.view.leaving = make(map[string]bool, len(d.leaving), context.temp_allocator)
	for k in d.leaving {
		d.view.leaving[strings.clone(k, context.temp_allocator)] = true
	}
	d.view.kept = kept_now(d)
	making := making_now(d)
	failing := make(map[string]bool, len(d.pool_failed), context.temp_allocator)
	for k, t in d.pool_failed {
		failing[k] = time.diff(t, now) < POOL_FAILED_HOLD
	}
	sync.mutex_unlock(&d.mu)
	building := builds_snapshot(d)

	any_ok, all_ok := false, true
	owned := make([dynamic]Owned_Vm, 0, 8, context.temp_allocator) // job VMs
	warm_vms := make([dynamic]Owned_Vm, 0, 8, context.temp_allocator)
	kept_vms := make([dynamic]Owned_Vm, 0, 2, context.temp_allocator)
	for &pr, pi in d.cfg.providers {
		machines, err := pr.type.list(&pr)
		if err != "" {
			// Once per outage: this comes back every tick.
			if !d.provider_down[pi] {
				log.errorf("provider %s: listing machines: %s; its pools take no jobs until it answers", pr.name, err)
			}
			d.provider_down[pi] = true
			tp[pi].err = err
			all_ok = false
			continue
		}
		if d.provider_down[pi] {
			log.infof("provider %s answers again", pr.name)
			d.provider_down[pi] = false
		}
		d.provider_ok_at[pi] = time.now()
		tp[pi] = Tick_Provider{machines = machines, ok = true}
		any_ok = true
		for m in machines {
			if o, ok := listed_owned(d, &d.view, m, pi); ok {
				append(&warm_vms if o.warm else &kept_vms if o.kept else &owned, o)
			}
		}
	}
	// What each pool clones from in this tick: a definition it names may have a newer template.
	d.view.templates = make([][]Template, len(d.cfg.pools), context.temp_allocator)
	for p, i in d.cfg.pools {
		d.view.templates[i] = pool_templates(p, tp[p.provider].machines)
	}
	d.view.memory = memory_used(d, tp, making)
	d.view.memory_wants = make([dynamic][]Mem_Need, 0, 4, context.temp_allocator)
	builds_tick(d, tp, building)
	if !any_ok {
		return
	}
	d.view.all_listed = all_ok

	// Waiting jobs, per scope: needed both to spot VMs whose job was never taken and to schedule.
	all_jobs := waiting_jobs(d)
	jobs: []Scoped_Job
	jobs, d.view.unserved_left_out = limit_unserved(d.cfg.pools, merge_jobs(all_jobs))
	d.view.checked = true
	d.view.scope_jobs = all_jobs
	d.view.jobs = jobs
	note_waiting(d, &d.view)
	listed := make(map[string]string, 16, context.temp_allocator) // job handle -> its status in Forgejo's list
	scope_ok := make(map[string]bool, len(all_jobs), context.temp_allocator)
	for sj in all_jobs {
		scope_ok[sj.scope] = sj.ok
		for j in sj.jobs {
			listed[strings.to_lower(j.handle, context.temp_allocator)] = j.status
		}
	}

	d.view.repo_use = make(map[Repo_Use]int, 8, context.temp_allocator)
	in_use := make(map[string]int, len(d.cfg.pools), context.temp_allocator) // pool -> VMs counting against max
	handles := make(map[string]bool, len(owned), context.temp_allocator)
	for o in owned {
		handles[o.handle] = true
		if o.handle in inflight {
			continue
		}
		if listed[o.handle] == "running" {
			sync.guard(&d.mu)
			if tr, found := d.trouble[o.pool]; found && trouble_over(tr, job_age(o, time.time_to_unix(now)), now) {
				log.infof("pool %s: its machines work again", o.pool)
				delete_key(&d.trouble, o.pool)
			}
		}
		if !reap(d, o, listed, scope_ok) {
			in_use[o.pool] += 1
			d.view.repo_use[{o.pool, o.repo_id}] += 1
		}
	}
	claimed := make(map[string]bool, len(inflight), context.temp_allocator) // warm VMs that launches took
	for _, l in inflight {
		in_use[l.pool] += 1
		d.view.repo_use[{l.pool, l.repo_id}] += 1
		if l.machine != "" {
			claimed[l.machine] = true
		}
	}
	for pool, n in filling {
		in_use[pool] += n
	}
	tend_kept(d, kept_vms[:], claimed, filling_vms, &in_use, &handles)
	held := make(map[string]int, len(d.cfg.pools), context.temp_allocator)
	warm := tend_warm(d, warm_vms[:], claimed, filling_vms, &in_use, &held)

	// Forget what was noted about VMs that are gone (only if every provider could be listed).
	if all_ok {
		live := make(map[string]bool, 16, context.temp_allocator)
		for t, pi in tp {
			for m in t.machines {
				live[machine_key(d, pi, m.id)] = true
			}
		}
		forget_gone(&d.idle_since, live)
		forget_gone(&d.gone_since, live)
		forget_gone(&d.warm_ready, live)
		forget_kept(d, kept_vms[:])
		{
			sync.guard(&d.mu)
			forget_gone(&d.given_up, live)
		}
		gone := make([dynamic]string, 0, 4, context.temp_allocator)
		for k, t in d.handed_out {
			if k not_in live || time.since(t) >= HANDED_OUT_HOLD {
				append(&gone, k)
			}
		}
		for k in gone {
			key_drop(&d.handed_out, k)
		}
	}

	if !restart_wanted(d) {
		schedule(d, jobs, inflight, handles, backoff, failing, &in_use, &warm, tp)
		if !d.once {
			warm_give_way(d, &warm, tp)
			refill_warm(d, warm, filling, held, &in_use, tp)
		}
	}

	if d.tick % SWEEP_EVERY == 1 {
		sweep_runners(d)
	}
}

// pool_now is a pool with the templates it clones from in this tick (pool_templates). Main thread
// only. Those templates are gone when the tick ends: a thread copies the one it works with.
pool_now :: proc(d: ^Daemon, i: int) -> Pool {
	p := d.cfg.pools[i]
	if i < len(d.view.templates) {
		p.templates = d.view.templates[i]
	}
	if i < len(d.view.warm_off) && d.view.warm_off[i] {
		p.warm = 0
	}
	return p
}

@(private = "file")
pool_now_by_name :: proc(d: ^Daemon, name: string) -> (Pool, bool) {
	for p, i in d.cfg.pools {
		if p.name == name {
			return pool_now(d, i), true
		}
	}
	return {}, false
}

// template_clone copies a template for a launch or refill thread, which frees it (template_free).
@(private = "file")
template_clone :: proc(t: Template) -> Template {
	return Template{node = strings.clone(t.node), id = strings.clone(t.id)}
}

@(private = "file")
template_free :: proc(t: Template) {
	delete(t.node)
	delete(t.id)
}

// on_node: " on <node>" for log messages, or "" for providers without nodes.
on_node :: proc(node: string) -> string {
	return fmt.tprintf(" on %s", node) if node != "" else ""
}

// forget_gone drops the entries of machines that are not live.
forget_gone :: proc(m: ^map[string]$V, live: map[string]bool) {
	gone := make([dynamic]string, 0, 4, context.temp_allocator)
	for k in m {
		if k not_in live {
			append(&gone, k)
		}
	}
	for k in gone {
		key_drop(m, k)
	}
}

// waiting_jobs lists waiting jobs once per scope, also those that no pool can run.
waiting_jobs :: proc(d: ^Daemon) -> []Scope_Jobs {
	scopes := make(map[string]bool, 4, context.temp_allocator)
	for p in d.cfg.pools {
		scopes[p.scope] = true
	}
	out := make([dynamic]Scope_Jobs, 0, len(scopes), context.temp_allocator)
	for scope in scopes {
		jobs, err := fj_waiting_jobs(d.fj, scope)
		if err != "" {
			log.errorf("listing jobs (%s): %s", scope, err)
		}
		append(&out, Scope_Jobs{scope = scope, jobs = jobs, ok = err == "", err = err})
	}
	return out[:]
}

// give_up notes that a job VM must go, but may still be there: it could not be destroyed, or it may
// have got a job's tags without the launch knowing. From then on every tick tries to destroy it
// (reap), and it counts against its pool until it is gone. The runner tells it from a later machine
// with its id, and from a warm VM that never got the tags. Any thread.
give_up :: proc(d: ^Daemon, key: string, runner: i64) {
	sync.guard(&d.mu)
	key_put(&d.given_up, key, runner)
}

@(private = "file")
is_given_up :: proc(d: ^Daemon, key: string, runner: i64) -> bool {
	sync.guard(&d.mu)
	r, found := d.given_up[key]
	return found && r == runner
}

// reap destroys a job VM that is done, stuck or too old. Returns true if it is gone: one that failed
// at its job goes a little later, with machine_farewell, and one that can't be destroyed is tried
// again in the next tick (give_up).
// listed holds the status of every job in Forgejo's lists, by handle: jobs that wait for a runner,
// and jobs that are running. scope_ok says which scopes' lists could be read this tick. The
// decision itself is stuck_reason's (model.odin).
reap :: proc(d: ^Daemon, o: Owned_Vm, listed: map[string]string, scope_ok: map[string]bool) -> bool {
	p, known := pool_by_name(d.cfg.pools, o.pool)
	scope := p.scope if known else "admin"
	key := owned_key(d, o)
	if d.view.leaving[key] {
		return false
	}
	if is_given_up(d, key, o.runner_id) {
		log.infof("vm %s (pool %s, job %s): OrcJo gave it up; destroying", key, o.pool, o.handle)
		key_drop(&d.idle_since, key)
		key_drop(&d.gone_since, key)
		if !destroy_job_vm(d, o, scope) {
			return false
		}
		d.view.destroyed[key] = true
		return true
	}
	kind: End_Kind
	reason: string
	user, wanted := removal_of(d, o)
	switch {
	case o.status == "stopped" && listed[o.handle] == "waiting":
		kind, reason = .Finished, "powered off before its runner took the job"
	case o.status == "stopped":
		kind, reason = .Finished, "finished (powered off)"
	case !known:
		kind, reason = .Pool_Gone, "pool no longer configured"
	case wanted:
		kind, reason = .Removed, fmt.tprintf("removed by %s in the web interface", user)
	case:
		f := Vm_Facts{uptime = job_age(o, time.time_to_unix(time.now())), jobs_known = scope_ok[scope], job_waiting = listed[o.handle] == "waiting", job_running = listed[o.handle] == "running"}
		// The runner is looked up when its job is no longer waiting (taken, cancelled or
		// done) or when the job list is unknown and the VM is past assign_timeout.
		if (f.jobs_known && !f.job_waiting) || (!f.jobs_known && f.uptime > i64(p.assign_timeout)) {
			r, found, err := fj_get_runner(d.fj, scope, o.runner_id)
			if err != "" {
				log.warnf("vm %s: checking runner %d: %s", key, o.runner_id, err)
				return false
			}
			f.runner_checked = true
			f.runner_found = found
			f.runner_status = r.status
			if found && r.status == "idle" && f.jobs_known && !f.job_waiting {
				f.idle_for = seen_for(&d.idle_since, key)
				f.job_status = job_status(d, o)
			} else {
				key_drop(&d.idle_since, key)
			}
			if !found {
				f.gone_for = seen_for(&d.gone_since, key)
				if f.gone_for >= GONE_GRACE && f.uptime > i64(p.assign_timeout) {
					f.job_status = job_status(d, o)
				}
			} else {
				key_drop(&d.gone_since, key)
			}
		}
		kind, reason = stuck_reason(p^, f)
	}
	if kind == .None {
		return false
	}
	log.infof("vm %s (pool %s, job %s): %s; destroying", key, o.pool, o.handle, reason)
	key_drop(&d.idle_since, key)
	key_drop(&d.gone_since, key)
	if known && listed[o.handle] == "waiting" && machine_log_wanted(kind, true) {
		// To the job this is a launch that failed, though everything was delivered.
		sync.guard(&d.mu)
		d.pool_failed[p.name] = time.now()
		pool_trouble(d, p.name)
		back_off(d, o.handle, fmt.tprintf("vm %s: %s", key, reason))
	}
	if known && machine_log_wanted(kind, listed[o.handle] == "waiting") && (p.keep_failed > 0 || (d.history != nil && d.cfg.providers[o.provider].type.logs != nil)) {
		if machine_farewell(d, o, kind, reason, scope) {
			return false
		}
	}
	if !remove_job_vm(d, o, kind, reason, scope) {
		return false
	}
	d.view.destroyed[key] = true
	return true
}

// back_off keeps a job from being launched again for RETRY_BACKOFF. The caller holds d.mu.
@(private = "file")
back_off :: proc(d: ^Daemon, handle, err: string) {
	if handle not_in d.backoff {
		d.backoff[strings.clone(handle)] = Backoff{until = time.time_add(time.now(), RETRY_BACKOFF), err = strings.clone(err)}
	}
}

// pool_trouble notes that a machine of a pool did not get to work on its job. pool is the config's
// string. The caller holds d.mu.
@(private = "file")
pool_trouble :: proc(d: ^Daemon, pool: string) {
	now := time.now()
	t := d.trouble[pool]
	before := t.failures
	trouble_add(&t, now)
	d.trouble[pool] = t
	if t.failures > max(before, 1) {
		log.warnf("pool %s: its machines start but don't get to work; no new ones for %s", pool, short_duration(i64(time.duration_seconds(time.diff(now, t.until)))))
	}
}

// pool_held: for how long a pool makes no new machines, since its last ones did not work.
@(private = "file")
pool_held :: proc(d: ^Daemon, pool: string) -> time.Duration {
	sync.guard(&d.mu)
	return max(time.diff(time.now(), d.trouble[pool].until), 0)
}

// seen_for returns how long key has been in m, and puts it there if it is not.
@(private = "file")
seen_for :: proc(m: ^map[string]time.Time, key: string) -> time.Duration {
	now := time.now()
	if since, seen := m[key]; seen {
		return time.diff(since, now)
	}
	key_put(m, key, now)
	return 0
}

// job_status asks Forgejo for the status of a job VM's job, or "" if that can't be known (a VM
// tagged before job and repository IDs were, or a token without read:repository).
job_status :: proc(d: ^Daemon, o: Owned_Vm) -> string {
	if o.job_id == 0 || o.repo_id == 0 {
		return ""
	}
	repo, rerr := repo_name(d, o.repo_id)
	if rerr != "" {
		log.debugf("vm %s: repository %d: %s", o.id, o.repo_id, rerr)
		return ""
	}
	job, err := fj_job(d.fj, repo, o.job_id)
	if err != "" {
		log.debugf("vm %s: job %d: %s", o.id, o.job_id, err)
		return ""
	}
	return job.status
}

// repo_name returns a repository's "owner/name", asking Forgejo only the first time. Main thread
// only. Where the name decides something, ask again: a repository can be renamed (job_allowed).
repo_name :: proc(d: ^Daemon, id: i64) -> (name: string, err: string) {
	if known, cached := d.repo_names[id]; cached {
		return known, ""
	}
	if name, err = fj_repo_name(d.fj, id); err != "" {
		return
	}
	name = strings.clone(name)
	d.repo_names[id] = name
	record(d, Repo_Named{id = id, name = name})
	return
}

destroy_vm :: proc(d: ^Daemon, provider: int, node, id: string, running: bool) -> (gone: bool) {
	pr := &d.cfg.providers[provider]
	if running {
		if err := pr.type.stop(pr, node, id); err != "" {
			log.warnf("vm %s/%s: stop: %s", pr.name, id, err)
		}
	}
	if err := pr.type.destroy(pr, node, id); err != "" {
		log.errorf("vm %s/%s: destroy: %s", pr.name, id, err)
		return false
	}
	return true
}

// tend_warm destroys warm VMs that are stopped, stale, unhealthy or above their pool's warm
// count, and returns the rest per pool, the one up longest first. Warm VMs that a launch took or
// that are still being cloned are left alone: those count against max through the launch or the
// refill. The ones returned are counted in in_use, and so are those that could not be destroyed.
//
// held counts, per pool, warm VMs that are neither offered nor destroyed this tick, but still
// count as the pool's warm VMs (refill_warm makes no replacement for them).
tend_warm :: proc(d: ^Daemon, warm_vms: []Owned_Vm, claimed, filling_vms: map[string]bool, in_use, held: ^map[string]int) -> map[string][dynamic]Owned_Vm {
	out := make(map[string][dynamic]Owned_Vm, len(d.cfg.pools), context.temp_allocator)
	for vm in warm_vms {
		o := vm
		key := owned_key(d, o)
		pr := &d.cfg.providers[o.provider]
		if key in claimed || key in filling_vms {
			continue
		}
		// A warm VM a job took a moment ago may still be listed with its warm tags (the launch
		// ended, or the list lags behind its re-tag): count it, but never offer it again. If the
		// launch left it warm, it is offered once the hold is over.
		if t, found := d.handed_out[key]; found && time.since(t) < HANDED_OUT_HOLD {
			in_use[o.pool] += 1
			held[o.pool] += 1
			continue
		}
		if user, wanted := removal_of(d, o); wanted {
			if !destroy_warm(d, o, fmt.tprintf("removed by %s in the web interface", user)) {
				in_use[o.pool] += 1
			}
			continue
		}
		// A provider's list may lag (PVE's cluster list refreshes status about every 10 s), so a
		// warm VM started a moment ago may still be listed as stopped: ask the VM itself.
		if o.status != "running" {
			st, err := pr.type.status(pr, o.node, o.id)
			if err != "" {
				log.warnf("warm vm %s: status: %s", key, err)
				in_use[o.pool] += 1
				held[o.pool] += 1
				continue
			}
			o.status = st.status
			o.uptime = st.uptime
		}
		p, known := pool_now_by_name(d, o.pool)
		reason := ""
		switch {
		case !known:
			reason = "pool no longer configured"
		case p.provider != o.provider:
			reason = fmt.tprintf("pool %s now uses provider %s", p.name, d.cfg.providers[p.provider].name)
		case:
			reason = warm_stale_reason(p, o)
		}
		if reason == "" && !d.warm_ready[key] && o.uptime > i64(p.boot_timeout) {
			if pr.type.agent_ping(pr, o.node, o.id) {
				key_put(&d.warm_ready, key, true)
				sync.guard(&d.mu)
				count_failure(d, p.name, true)
			} else {
				{
					sync.guard(&d.mu)
					count_failure(d, p.name, false)
				}
				reason = fmt.tprintf("guest agent did not answer within boot_timeout (%ds)", p.boot_timeout)
			}
		}
		if reason != "" {
			if !destroy_warm(d, o, reason) {
				in_use[o.pool] += 1
			}
			continue
		}
		if o.pool not_in out {
			out[o.pool] = make([dynamic]Owned_Vm, 0, 4, context.temp_allocator)
		}
		append(&out[o.pool], o)
	}
	for pool, &list in out {
		warm_order(list[:])
		p, _ := pool_now_by_name(d, pool)
		if d.view.paused[pool] {
			for len(list) > 0 {
				if !destroy_warm(d, pop(&list), "the pool is paused") {
					in_use[pool] += 1
				}
			}
		}
		off := false // the pool has a warm count, but not at this hour
		for q, i in d.cfg.pools {
			off |= q.name == pool && q.warm > 0 && i < len(d.view.warm_off) && d.view.warm_off[i]
		}
		for len(list) > p.warm {
			if !destroy_warm(d, pop(&list), "outside the pool's warm_hours" if off else fmt.tprintf("above the pool's warm count (%d)", p.warm)) {
				in_use[pool] += 1
			}
		}
		in_use[pool] += len(list)
	}
	return out
}

// destroy_warm returns false if the warm VM is still there.
destroy_warm :: proc(d: ^Daemon, o: Owned_Vm, reason: string) -> (gone: bool) {
	key := owned_key(d, o)
	log.infof("warm vm %s (pool %s): %s; destroying", key, o.pool, reason)
	key_drop(&d.warm_ready, key)
	if gone = destroy_vm(d, o.provider, o.node, o.id, o.status == "running"); gone {
		d.view.destroyed[key] = true
	}
	return
}

// Node_Cache loads a provider's node list once per tick, when a clone first needs it. Picks
// reserve memory in it, so a burst in one tick spreads across nodes.
Node_Cache :: struct {
	nodes:  []Node,
	loaded: bool,
	ok:     bool,
}

// place picks the template for a new machine in pool and counts it against its node, or
// returns ok=false (and logs why) when there is none to be had this tick. If that is only for want
// of memory (max_memory), short is where it would have gone, the place with most memory free first.
place :: proc(d: ^Daemon, pool: Pool, tp: []Tick_Provider) -> (tpl: Template, short: []Mem_Need, ok: bool) {
	t := &tp[pool.provider]
	pr := &d.cfg.providers[pool.provider]
	if !t.nodes.loaded {
		t.nodes.loaded = true
		err: string
		if t.nodes.nodes, err = provider_nodes(pr); err != "" {
			log.errorf("provider %s: listing nodes: %s", pr.name, err)
		} else {
			t.nodes.ok = true
		}
	}
	if !t.nodes.ok {
		return
	}
	// The best template that fits. One that does not is left out, and the next best is tried.
	needs := make([dynamic]Mem_Need, 0, 2, context.temp_allocator)
	p := pool
	p.templates = slice.clone(pool.templates, context.temp_allocator)
	for {
		if tpl, ok = pick_template(p, t.nodes.nodes); !ok {
			if len(needs) == 0 {
				log.warnf("pool %s: no online node with a template", pool.name)
			}
			return {}, needs[:], false
		}
		n := Mem_Need{{pool.provider, tpl.node}, template_memory(pr, tpl, t.machines)}
		if memory_fits(d, n.place, n.need) {
			memory_take(d, n.place, n.need)
			reserve_template_mem(t.nodes.nodes, tpl, t.machines)
			return tpl, nil, true
		}
		append(&needs, n)
		left := 0
		for other in p.templates {
			if other != tpl {
				p.templates[left] = other
				left += 1
			}
		}
		p.templates = p.templates[:left]
	}
}

// refill_warm starts cloning warm VMs for pools that have fewer than `warm`, in the slots that
// waiting jobs left free (it runs after schedule).
refill_warm :: proc(d: ^Daemon, warm: map[string][dynamic]Owned_Vm, filling, held: map[string]int, in_use: ^map[string]int, tp: []Tick_Provider) {
	now := time.now()
	for _, pi in d.cfg.pools {
		p := pool_now(d, pi)
		if p.warm == 0 || !tp[p.provider].ok || d.view.paused[p.name] {
			continue
		}
		sync.mutex_lock(&d.mu)
		until, backing_off := d.warm_backoff[p.name]
		sync.mutex_unlock(&d.mu)
		if (backing_off && time.diff(now, until) > 0) || pool_held(d, p.name) > 0 {
			continue
		}
		have := filling[p.name] + held[p.name]
		if list, found := warm[p.name]; found {
			have += len(list)
		}
		for _ in 0 ..< warm_refills(p, have, in_use[p.name]) {
			// What waits for memory comes first, wherever it could go.
			rest := p
			rest.templates = make([]Template, len(p.templates), context.temp_allocator)
			n := 0
			for tpl in p.templates {
				if !memory_wanted(d, {p.provider, tpl.node}) {
					rest.templates[n] = tpl
					n += 1
				}
			}
			rest.templates = rest.templates[:n]
			if n == 0 {
				break
			}
			tpl, _, tok := place(d, rest, tp)
			if !tok {
				break
			}
			in_use[p.name] += 1
			start_refill(d, pi, tpl, template_memory(&d.cfg.providers[p.provider], tpl, tp[p.provider].machines))
		}
	}
}

Refill_Args :: struct {
	d:    ^Daemon,
	pool: int,
	tpl:  Template,
	making: ^Making,
}

start_refill :: proc(d: ^Daemon, pool: int, tpl: Template, mem: i64) {
	name := d.cfg.pools[pool].name
	sync.mutex_lock(&d.mu)
	d.filling[name] += 1
	making := making_begin(d, d.cfg.pools[pool].provider, tpl.node, mem)
	sync.mutex_unlock(&d.mu)
	args := new(Refill_Args)
	args^ = Refill_Args{d = d, pool = pool, tpl = template_clone(tpl), making = making}
	log.infof("pool %s: cloning a warm VM%s", name, on_node(tpl.node))
	thread.create_and_start_with_poly_data(args, refill, self_cleanup = true)
}

// refill runs in its own thread: clone, tag, start. It does not wait for the guest agent; the
// main loop checks that the agent answers within boot_timeout. On failure it undoes what it made
// and holds off the pool's refills for RETRY_BACKOFF.
refill :: proc(a: ^Refill_Args) {
	context.logger = g_logger
	d := a.d
	pool := d.cfg.pools[a.pool]
	t0 := time.now()

	pr := &d.cfg.providers[pool.provider]
	reserved := "" // the machine key registered in filling_vms
	id := "" // the machine made, once it exists
	ok := false
	stage := Launch_Stage.Clone
	err: string
	defer {
		if !ok {
			log.errorf("pool %s: warm VM: %s", pool.name, err)
			record(d, Launch_Failed{pool = pool.name, stage = stage, err = err})
			if id != "" {
				destroy_vm(d, pool.provider, a.tpl.node, id, true)
			}
		}
		sync.mutex_lock(&d.mu)
		if !ok {
			d.warm_backoff[pool.name] = time.time_add(time.now(), RETRY_BACKOFF)
			count_failure(d, pool.name, false) // that it works is only known once its agent answers
		}
		d.filling[pool.name] -= 1
		making_end(d, a.making)
		if reserved != "" {
			key_drop(&d.filling_vms, reserved)
		}
		sync.mutex_unlock(&d.mu)
		template_free(a.tpl)
		free(a)
		free_all(context.temp_allocator)
	}

	{
		sync.mutex_lock(&d.clone_mu)
		defer sync.mutex_unlock(&d.clone_mu)
		new_id: string
		if new_id, err = pr.type.new_id(pr, pool.name); err != "" {
			err = fmt.tprintf("new id: %s", err)
			return
		}
		reserved = machine_key(d, pool.provider, new_id)
		sync.mutex_lock(&d.mu)
		key_put(&d.filling_vms, reserved, true)
		delete(a.making.machine)
		a.making.machine = strings.clone(reserved)
		sync.mutex_unlock(&d.mu)
		req := Create_Request {
			template    = a.tpl,
			id          = new_id,
			pool        = pool.name,
			tags        = warm_tags(pool.name, a.tpl.id),
			description = fmt.tprintf("OrcJo warm VM\npool: %s", pool.name),
		}
		if err = pr.type.create(pr, req); err != "" {
			err = fmt.tprintf("clone %s -> %s/%s%s: %s", a.tpl.id, pr.name, new_id, on_node(a.tpl.node), err)
			return
		}
		id = new_id
	}
	stage = .Start
	if err = pr.type.start(pr, a.tpl.node, id); err != "" {
		err = fmt.tprintf("starting vm %s: %s", reserved, err)
		return
	}
	ok = true
	log.infof("pool %s: warm vm %s started%s (%.1fs)", pool.name, reserved, on_node(a.tpl.node), time.duration_seconds(time.since(t0)))
}

// schedule starts a launch for each waiting job that has none. Of the pools that can run it, a
// job takes the first with a warm VM, else the first with a slot free: so it overflows to the
// next pool when one is full, its repository has its share there (repo_max), its provider is down,
// the memory is used up (max_memory) or no node has a template. Why a job has to wait goes to
// d.view.why, for the web interface.
schedule :: proc(d: ^Daemon, jobs: []Scoped_Job, inflight: map[string]Launch, handles, backoff, failing: map[string]bool, in_use: ^map[string]int, warm: ^map[string][dynamic]Owned_Vm, tp: []Tick_Provider) {
	for job in jobs {
		if job.key in handles || job.key in inflight || job.key in backoff {
			continue
		}
		repo: Job_Repo
		pools := find_pools(d.cfg.pools, job.scopes[:], job.runs_on, failing)
		if len(pools) == 0 {
			log.debugf("job %d %v: %s", job.id, job.runs_on, no_pool_reason(d.cfg.pools, job.scopes[:], job.runs_on))
			continue
		}
		open := not_paused(d.cfg.pools, pools, d.view.paused)
		if take_warm(d, job, open, warm, &repo, tp) {
			continue
		}
		why := make([dynamic]string, 0, len(pools), context.temp_allocator)
		if take_slot(d, job, open, in_use, &repo, tp, &why) {
			continue
		}
		for pi in pools {
			if name := d.cfg.pools[pi].name; d.view.paused[name] {
				append(&why, fmt.tprintf("%s: the pool is paused", name))
			}
		}
		d.view.why[job.key] = strings.join(why[:], "; ", context.temp_allocator)
		log.debugf("job %d %v: %s", job.id, job.runs_on, d.view.why[job.key])
	}
}

@(private = "file")
take_warm :: proc(d: ^Daemon, job: Scoped_Job, pools: []int, warm: ^map[string][dynamic]Owned_Vm, repo: ^Job_Repo, tp: []Tick_Provider) -> bool {
	for pi in pools {
		pool := pool_now(d, pi)
		// A warm VM already counts against max; taking it changes nothing there.
		list, found := &warm[pool.name]
		if !found || len(list) == 0 || !tp[pool.provider].ok || repo_full(d, pool, job) || !job_allowed(d, pool, job, repo) {
			continue
		}
		o := list[0]
		ordered_remove(list, 0)
		key_put(&d.handed_out, owned_key(d, o), time.now())
		// warm_stale_reason has made sure the template is there.
		tpl: Template
		for t in pool.templates {
			if t.node == o.node && t.id == o.template {
				tpl = t
			}
		}
		start_launch(d, job, pi, tpl, o.id, template_memory(&d.cfg.providers[pool.provider], tpl, tp[pool.provider].machines))
		return true
	}
	return false
}

// take_slot adds to why what is wrong with each pool it passes by.
@(private = "file")
take_slot :: proc(d: ^Daemon, job: Scoped_Job, pools: []int, in_use: ^map[string]int, repo: ^Job_Repo, tp: []Tick_Provider, why: ^[dynamic]string) -> bool {
	needs := make([dynamic]Mem_Need, 0, 2, context.temp_allocator)
	for pi in pools {
		pool := pool_now(d, pi)
		reason: string
		held := pool_held(d, pool.name)
		switch {
		case !tp[pool.provider].ok: // in_use is unknown then
			reason = fmt.tprintf("provider %s does not answer", d.cfg.providers[pool.provider].name)
		case pool.max == 0:
			reason = "its max is 0"
		case repo_full(d, pool, job):
			name := d.repo_names[job.repo_id] or_else "its repository"
			reason = fmt.tprintf("%s already has %d machine%s there, the most for one repository", name, pool.repo_max, "" if pool.repo_max == 1 else "s")
		case in_use[pool.name] >= pool.max:
			reason = fmt.tprintf("all %d machines are in use", pool.max) if pool.max != 1 else "its machine is in use"
			// Waiting for a slot does not help a job that the pool will never take. The name may be
			// an old one, but here it decides nothing.
			if name, known := d.repo_names[job.repo_id]; known && len(pool.repos) > 0 && !repo_allowed(pool.repos, name) {
				reason = fmt.tprintf("the pool does not take jobs of %s", name)
			}
		case !job_allowed(d, pool, job, repo):
			reason = fmt.tprintf("the pool does not take jobs of %s", repo.name) if repo.name != "" else "the job's repository could not be looked up"
		case held > 0:
			reason = fmt.tprintf("its last machines did not work, so it makes no new one for %s", short_duration(i64(time.duration_seconds(held)) + 1))
		case:
			tpl, short, ok := place(d, pool, tp)
			if ok {
				in_use[pool.name] += 1
				start_launch(d, job, pi, tpl, "", template_memory(&d.cfg.providers[pool.provider], tpl, tp[pool.provider].machines))
				return true
			}
			if len(short) > 0 {
				reason = memory_short(d, short[0])
				append(&needs, ..short)
				break
			}
			reason = "there is no template for it on a node that is online" if tp[pool.provider].nodes.ok else "the provider's nodes could not be listed"
		}
		append(why, fmt.tprintf("%s: %s", pool.name, reason))
	}
	memory_want(d, needs[:])
	return false
}

// Repo_Use: a pool and a repository whose jobs have machines there.
Repo_Use :: struct {
	pool: string,
	repo: i64,
}

// repo_full: whether the job's repository has all the machines that the pool lets one have.
@(private = "file")
repo_full :: proc(d: ^Daemon, pool: Pool, job: Scoped_Job) -> bool {
	return pool.repo_max > 0 && d.view.repo_use[{pool.name, job.repo_id}] >= pool.repo_max
}

// Job_Repo is the name of a job's repository, looked up when a pool first asks for it.
Job_Repo :: struct {
	loaded: bool,
	name:   string, // "" if it could not be looked up
}

// job_allowed: whether a pool's `repos` covers the job's repository. The name is asked of Forgejo
// each time rather than taken from repo_names: a repository can be renamed or change owner.
@(private = "file")
job_allowed :: proc(d: ^Daemon, pool: Pool, job: Scoped_Job, repo: ^Job_Repo) -> bool {
	if len(pool.repos) == 0 {
		return true
	}
	if !repo.loaded {
		repo.loaded = true
		err: string
		if repo.name, err = fj_repo_name(d.fj, job.repo_id); err != "" {
			log.warnf("job %d: looking up repository %d: %s; pools with a repos list won't take it", job.id, job.repo_id, err)
			repo.name = ""
		}
	}
	return repo_allowed(pool.repos, repo.name)
}

Launch_Args :: struct {
	d:       ^Daemon,
	pool:    int,
	tpl:     Template, // for a warm VM: its node and the template it was cloned from (heap)
	warm:    string, // the id of the warm VM this launch takes (heap), or "" to clone one
	job_id:  i64,
	repo_id: i64,
	run_id:  i64,
	handle:  string, // heap
	runs_on: []string, // heap
	html:    string, // heap
	making:  ^Making,
}

// Launch_Stage: the step of a launch that failed. launch_stage_names are names in the history
// database and in /metrics, so keep those.
Launch_Stage :: enum {
	Runner, // making the runner in Forgejo
	Assign, // handing the job a warm VM
	Clone,
	Start,
	Agent, // waiting for the guest agent
	Token, // writing the runner's token
	Job, // writing job.json
}

@(rodata)
launch_stage_names := [Launch_Stage]string {
	.Runner = "runner",
	.Assign = "assign",
	.Clone  = "clone",
	.Start  = "start",
	.Agent  = "agent",
	.Token  = "token",
	.Job    = "job.json",
}

start_launch :: proc(d: ^Daemon, job: Scoped_Job, pool: int, tpl: Template, warm_id: string, mem: i64) {
	handle := strings.to_lower(job.handle)
	prov := d.cfg.pools[pool].provider
	claim := machine_key(d, prov, warm_id, context.allocator) if warm_id != "" else ""
	sync.mutex_lock(&d.mu)
	// A warm VM is claimed here, before the thread starts: the main loop chooses it and the
	// next tick sees it in the launch map, so no second job and no reap can take it.
	d.launching[handle] = Launch{pool = d.cfg.pools[pool].name, machine = claim, repo_id = job.repo_id}
	making := making_begin(d, prov, tpl.node, mem, handle, claim)
	sync.mutex_unlock(&d.mu)
	d.view.repo_use[{d.cfg.pools[pool].name, job.repo_id}] += 1

	record(d, Launch_Started{job = job.job, seen = d.first_seen[handle], pool = d.cfg.pools[pool].name, provider = d.cfg.providers[prov].name, warm = warm_id != ""})

	runs_on := make([]string, len(job.runs_on))
	for l, i in job.runs_on {
		runs_on[i] = strings.clone(l)
	}
	args := new(Launch_Args)
	args^ = Launch_Args{d = d, pool = pool, tpl = template_clone(tpl), warm = strings.clone(warm_id), job_id = job.id, repo_id = job.repo_id, run_id = job.run_id, handle = handle, runs_on = runs_on, html = strings.clone(job.html_url), making = making}
	if warm_id != "" {
		log.infof("job %d %v -> pool %s, warm vm %s%s (%s)", job.id, job.runs_on, d.cfg.pools[pool].name, claim, on_node(tpl.node), job.html_url)
	} else {
		log.infof("job %d %v -> pool %s%s (%s)", job.id, job.runs_on, d.cfg.pools[pool].name, on_node(tpl.node), job.html_url)
	}
	thread.create_and_start_with_poly_data(args, launch, self_cleanup = true)
}

// count_failure counts the failures of a pool in a row, for the notifier. A machine works once its
// guest agent has answered. The caller holds d.mu.
@(private = "file")
count_failure :: proc(d: ^Daemon, pool: string, ok: bool) {
	if ok {
		delete_key(&d.pool_failures, pool)
	} else {
		d.pool_failures[pool] += 1
	}
}

// job_cache_url makes the address at which one job reaches the cache server, or "" if there is none.
// A cache that does not answer would only cost the job time, so the address is tried first.
job_cache_url :: proc(d: ^Daemon, repo_id, run_id: i64, max_lifetime: int) -> (url: string, err: string) {
	cfg := d.cfg.cache
	if cfg.url == "" {
		return
	}
	repo: string
	if repo, err = fj_repo_name(d.fj, repo_id); err != "" {
		return
	}
	run: Fj_Run
	if run, err = fj_run(d.fj, repo, run_id); err != "" {
		return
	}
	pr, ok := cache_pr(run)
	if !ok {
		return "", fmt.tprintf("can't tell whose code run %d is (event %q, ref %q)", run_id, run.trigger_event, run.prettyref)
	}
	resp, herr := d.fj.transport({method = "GET", url = strings.concatenate({cfg.url, "/"}, context.temp_allocator), timeout = CACHE_TRY_TIMEOUT})
	if herr != "" {
		return "", herr
	}
	if resp.status != 200 {
		return "", fmt.tprintf("the cache server answers HTTP %d", resp.status)
	}
	expires := time.time_add(time.now(), time.Duration(max_lifetime) * time.Second + CACHE_PASS_SLACK)
	pass := cache_pass_text({repo = repo_id, pr = pr, expires = time.time_to_unix(expires)}, cfg.key)
	return fmt.tprintf("%s/%s/", cfg.url, pass), ""
}

// lacks_address: whether a machine still has no network address after wait. If its provider can't
// tell, it is taken to have one.
@(private = "file")
lacks_address :: proc(pr: ^Provider, node, id: string, wait: time.Duration) -> bool {
	if pr.type.has_address == nil {
		return false
	}
	deadline := time.time_add(time.now(), wait)
	for {
		has, err := pr.type.has_address(pr, node, id)
		if err != "" {
			log.debugf("vm %s/%s: its network addresses: %s", pr.name, id, err)
		}
		if has || err != "" {
			return false
		}
		if time.diff(time.now(), deadline) <= 0 {
			return true
		}
		time.sleep(min(2 * time.Second, wait))
	}
}

@(private = "file")
no_address :: proc(pr: ^Provider, id: string) -> string {
	return fmt.tprintf("vm %s/%s got no network address, so its runner can't reach Forgejo; look at the DHCP server, which may have none left", pr.name, id)
}

// launch runs in its own thread: runner, clone (or take a warm VM), boot, mailbox. On failure it
// undoes what it made. A warm VM that fails before it is re-tagged stays warm; one that fails
// after is destroyed, and then the job is retried on the next tick without RETRY_BACKOFF. If the
// provider only says that re-tagging failed, the main loop sees which of the two it is (give_up).
launch :: proc(a: ^Launch_Args) {
	context.logger = g_logger
	d := a.d
	pool := d.cfg.pools[a.pool]
	t0 := time.now()
	elapsed :: proc(t0: time.Time) -> f64 {return time.duration_seconds(time.since(t0))}

	pr := &d.cfg.providers[pool.provider]
	runner: Fj_New_Runner
	id := "" // the machine this launch owns, once it does
	ok := false
	retry_now := false // the failure was this warm VM's, not the job's: retry at once
	machine_failed := false // set while a failure would be the provider's, not Forgejo's
	stage := Launch_Stage.Runner
	err: string
	defer {
		if !ok {
			log.errorf("job %d: %s%s", a.job_id, err, "; trying again" if retry_now else "")
			record(d, Launch_Failed{handle = a.handle, pool = pool.name, stage = stage, err = err})
			kept: i64
			if id != "" {
				#partial switch stage {
				case .Agent, .Token, .Job:
					o := Owned_Vm{provider = pool.provider, id = id, node = a.tpl.node, pool = pool.name, handle = a.handle, runner_id = runner.id, job_id = a.job_id, repo_id = a.repo_id, template = a.tpl.id}
					words := machine_log_read(d, pool, a.tpl.node, id, a.handle, err, runner.token)
					kept = machine_keep(d, pool, o, i64(elapsed(t0)))
					machine_log_keep(d, words, silent = stage == .Agent, kept = kept)
				}
				if kept == 0 && !destroy_vm(d, pool.provider, a.tpl.node, id, true) {
					give_up(d, machine_key(d, pool.provider, id), runner.id)
				}
			}
			if runner.id != 0 && kept == 0 {
				if derr := fj_delete_runner(d.fj, pool.scope, runner.id); derr != "" {
					log.warnf("job %d: deleting runner %d: %s", a.job_id, runner.id, derr)
				}
			}
		}
		sync.mutex_lock(&d.mu)
		if machine_failed && !ok {
			d.pool_failed[pool.name] = time.now()
		}
		if ok || !retry_now || stage != .Assign { // that a warm VM is off says little about the pool
			count_failure(d, pool.name, ok)
		}
		#partial switch stage {
		case .Agent, .Token, .Job:
			if !ok {
				pool_trouble(d, pool.name)
			}
		}
		if !ok && !retry_now {
			back_off(d, a.handle, err)
		}
		if a.handle in d.launching {
			k, l := delete_key(&d.launching, a.handle)
			delete(k)
			delete(l.machine)
		}
		making_end(d, a.making)
		sync.mutex_unlock(&d.mu)
		for l in a.runs_on {delete(l)}
		delete(a.runs_on)
		delete(a.html)
		delete(a.warm)
		template_free(a.tpl)
		free(a)
		free_all(context.temp_allocator)
	}

	name := fmt.tprintf("orcjo-%s-%s", pool.name, a.handle[:min(8, len(a.handle))])
	if runner, err = fj_create_runner(d.fj, pool.scope, name, strings.concatenate({RUNNER_DESC_PREFIX, a.handle}, context.temp_allocator)); err != "" {
		err = fmt.tprintf("creating runner: %s", err)
		return
	}
	sync.mutex_lock(&d.mu)
	if l, found := &d.launching[a.handle]; found {
		l.runner_id = runner.id
	}
	sync.mutex_unlock(&d.mu)

	machine_failed = a.warm == ""
	desc := fmt.tprintf("OrcJo job VM\njob: %s\nhandle: %s\nrunner: %d", a.html, a.handle, runner.id)
	tags := vm_tags(pool.name, a.handle, runner.id, a.job_id, a.repo_id, a.tpl.id)
	if a.warm != "" {
		stage = .Assign
		tags = vm_tags(pool.name, a.handle, runner.id, a.job_id, a.repo_id, a.tpl.id, time.time_to_unix(time.now()))
		// A warm VM that powered off would only fail at the agent, after boot_timeout.
		st, serr := pr.type.status(pr, a.tpl.node, a.warm)
		if serr != "" || st.status != "running" {
			err = fmt.tprintf("warm vm %s/%s is not running (%s%s)", pr.name, a.warm, st.status, serr)
			retry_now = true
			return
		}
		if err = pr.type.set_tags(pr, a.tpl.node, a.warm, tags, desc); err != "" {
			err = fmt.tprintf("assigning warm vm %s/%s: %s", pr.name, a.warm, err)
			// It may have the tags all the same, if only the answer got lost.
			give_up(d, machine_key(d, pool.provider, a.warm), runner.id)
			return
		}
		id = a.warm
		retry_now = true
	} else {
		stage = .Clone
		{
			sync.mutex_lock(&d.clone_mu)
			defer sync.mutex_unlock(&d.clone_mu)
			new_id: string
			if new_id, err = pr.type.new_id(pr, pool.name); err != "" {
				err = fmt.tprintf("new id: %s", err)
				return
			}
			// Known before it exists: the list may still show an earlier machine with this id.
			sync.mutex_lock(&d.mu)
			if l, found := &d.launching[a.handle]; found {
				delete(l.machine)
				l.machine = machine_key(d, pool.provider, new_id, context.allocator)
			}
			sync.mutex_unlock(&d.mu)
			req := Create_Request{template = a.tpl, id = new_id, pool = pool.name, tags = tags, description = desc}
			if err = pr.type.create(pr, req); err != "" {
				err = fmt.tprintf("clone %s -> %s/%s%s: %s", a.tpl.id, pr.name, new_id, on_node(a.tpl.node), err)
				return
			}
			id = new_id
		}
		stage = .Start
		if err = pr.type.start(pr, a.tpl.node, id); err != "" {
			err = fmt.tprintf("starting vm %s/%s: %s", pr.name, id, err)
			return
		}
		log.infof("job %d: vm %s/%s started%s (%.1fs)", a.job_id, pr.name, id, on_node(a.tpl.node), elapsed(t0))
	}

	stage = .Agent
	boot_deadline := time.time_add(t0, time.Duration(pool.boot_timeout) * time.Second)
	for !pr.type.agent_ping(pr, a.tpl.node, id) {
		if time.diff(time.now(), boot_deadline) < 0 {
			err = fmt.tprintf("vm %s/%s: guest agent did not answer within %ds", pr.name, id, pool.boot_timeout)
			return
		}
		time.sleep(2 * time.Second)
	}

	// The mailbox directory may appear a moment after the agent (Linux: a systemd RuntimeDirectory).
	stage = .Token
	mb := mailbox_for(pool.os)
	write_deadline := time.time_add(time.now(), 60 * time.Second)
	for {
		if err = pr.type.write_file(pr, a.tpl.node, id, mb.token_path, runner.token); err == "" {
			break
		}
		if time.diff(time.now(), write_deadline) < 0 {
			if lacks_address(pr, a.tpl.node, id, 0) {
				err = no_address(pr, id) // on Linux, the mailbox appears once the network is up
			} else {
				err = fmt.tprintf("vm %s/%s: writing token: %s", pr.name, id, err)
			}
			return
		}
		time.sleep(2 * time.Second)
	}
	// Without a network, the runner would only fail, and the machine switch itself off, saying nothing.
	if lacks_address(pr, a.tpl.node, id, d.address_wait) {
		err = no_address(pr, id)
		return
	}
	stage = .Job
	cache_url, cerr := job_cache_url(d, a.repo_id, a.run_id, pool.max_lifetime)
	if cerr != "" {
		log.warnf("job %d: it runs without the cache: %s", a.job_id, cerr)
	}
	msg := job_message_json(d.cfg.forgejo_url, runner.uuid, a.handle, a.runs_on, cache_url)
	if err = pr.type.write_file(pr, a.tpl.node, id, mb.job_path, msg); err != "" {
		err = fmt.tprintf("vm %s/%s: writing job.json: %s", pr.name, id, err)
		return
	}
	ok = true
	record(d, Delivered{handle = a.handle, pool = pool.name, machine = id, node = a.tpl.node, warm = a.warm != "", took = time.since(t0)})
	log.infof("job %d: delivered to vm %s/%s (%s, runner %d) in %.1fs", a.job_id, pr.name, id, "warm" if a.warm != "" else "cold clone", runner.id, elapsed(t0))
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
		// Every provider must be listed: a runner whose VM could not be seen is not an orphan.
		for &pr, pi in d.cfg.providers {
			machines, verr := pr.type.list(&pr)
			if verr != "" {
				log.debugf("sweep: provider %s: listing machines: %s", pr.name, verr)
				return
			}
			for m in machines {
				if o, ok := parse_owned(m, pi); ok && !o.warm && !o.kept {
					live[o.handle] = true
				}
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
			} else {
				record(d, Orphan_Deleted{})
			}
		}
	}
}
