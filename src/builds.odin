package orcjo

// Building templates. A [template.NAME] section (Definition) names what OrcJo builds, where and
// how often. Each provider it names, and on a provider with nodes each node, is a target: one
// place that has its own template of the definition.
//
// Every tick the main loop looks at each target's newest template, which the providers' lists
// carry in its tags (model.odin: template_tags), and starts a build thread where a new one is due
// or someone asked for one in the web interface. Nothing else is kept: after a restart the tags
// say again what is due. A finished template is taken up by the pools that name the definition
// in their next tick (pool_templates); the ones it replaces are removed here, once nothing is
// made from them, except the `keep` newest.
//
// A build works on a machine that carries build_tags until it is a template. One that a crash or
// a restart leaves behind is found by those tags and removed.

import "core:crypto"
import "core:fmt"
import "core:log"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:time/timezone"

TAG_BUILD :: "orcjo-build"

BUILD_RETRY :: 10 * time.Minute // after a failed build; doubled with each further failure
BUILD_RETRY_MAX :: 6 * time.Hour
BUILD_STOP_HOLD :: time.Hour // how long the schedule leaves a target alone after someone stopped its build
BUILD_SEEN_WAIT :: 2 * time.Minute // how long the schedule waits, at most, for the platform to list a new template
REMOVE_RETRY :: 10 * time.Minute // after an old template could not be removed
BUILD_LOG_MAX :: 256 * 1024 // bytes of a build's output that are kept

// Build is one build as it runs. The build thread owns it; what the main loop reads of it is
// guarded by Daemon.mu.
Build :: struct {
	d:        ^Daemon, // nil in a provider's own tests
	def:      Definition, // the configuration's, which lives as long as the process
	provider: int,
	node:     string, // the configuration's; "" on a provider without nodes
	handle:   string, // names the build in the history (heap)
	why:      string, // the user who asked, or "" for the schedule (heap)
	started:  time.Time,
	stop:     bool, // someone stopped it (atomic)
	// Guarded by d.mu:
	machine:  string, // the id of the machine it builds on, once chosen (heap)
	trial:    string, // the id of the machine it tests its template with, or "" (heap); see build_trial
	step:     string, // what it is doing (heap)
	// The build thread's own:
	quick:    bool, // tests: nothing waits
	logged:   int, // bytes of output so far
	lines:    [dynamic]string, // without a daemon: the log, for tests (temp)
}

Build_Result :: enum {
	Ok,
	Failed,
	Stopped,
}

@(rodata)
build_result_names := [Build_Result]string {
	.Ok      = "ok",
	.Failed  = "failed",
	.Stopped = "stopped",
}

// Build_Done is the last template that was built for a target.
Build_Done :: struct {
	id: string, // heap
	at: time.Time,
}

// Build_Failure: why a target's last build failed, and when the schedule tries again. Also for a
// build that someone stopped, without err: the schedule would start it again at once otherwise.
Build_Failure :: struct {
	count:   int,
	at:      time.Time,
	until:   time.Time,
	err:     string, // heap
	failing: bool, // the last build that ran to its end failed, also if a later one was stopped
}

// Build_Ask: a build someone asked for in the web interface (Shared_Snapshot.build_asks).
Build_Ask :: struct {
	definition, provider, node, user: string, // heap
}

// Template_Removal: a template someone wants removed (Shared_Snapshot.template_removals, by
// template key: "<provider>/<node>/<id>").
Template_Removal :: struct {
	user: string, // heap
	at:   time.Time,
}

// The history's events (history.odin).
Build_Started :: struct {
	handle, definition, provider, node, why: string,
}

Build_Output :: struct {
	handle, text: string,
}

Build_Ended :: struct {
	handle, template: string,
	result:           Build_Result,
	err:              string,
}

// Target_View is one target as a tick saw it, for the web interface. Temp-allocated.
Target_View :: struct {
	definition, base: string,
	provider, node:   string,
	template:         string, // the newest finished one, or ""
	built:            i64, // when that was built; 0 if there is none, or it does not say
	next:             i64, // when the schedule builds the next one; 0 if it has no schedule
	schedule:         string, // the definition's `rebuild`, in words
	building:         string, // the handle of the build that runs for it, or ""
	stopping:         bool, // someone stopped that build; it is cleaning up
	step:             string, // what that build is doing
	since:            time.Time, // when it started
	failed:           string, // why the last build failed, or ""
	failed_at:        time.Time,
	retry_at:         time.Time, // when the schedule tries again
	waits:            string, // why a build that is due or asked for can't start yet, or ""
}

build_tags :: proc(definition: string, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("%s;d-%s", TAG_BUILD, definition, allocator = allocator)
}

has_build_tag :: proc(tags: string) -> bool {
	for tag in strings.split(tags, ";", context.temp_allocator) {
		if strings.trim_space(tag) == TAG_BUILD {
			return true
		}
	}
	return false
}

target_key :: proc(definition, provider, node: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({definition, "/", provider, "/", node}, allocator)
}

template_key :: proc(provider, node, id: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({provider, "/", node, "/", id}, allocator)
}

// definition_nodes: the nodes a definition has targets on at one provider: its `nodes`, or one
// place without a name.
@(rodata)
NO_NODE := []string{""}

definition_nodes :: proc(def: Definition, pr: ^Provider) -> []string {
	if pr.type.nodes == nil {
		return NO_NODE
	}
	return def.nodes
}

// ---- what a provider's build calls ----

// build_log notes a step of the build: in its log, and in OrcJo's.
build_log :: proc(b: ^Build, format: string, args: ..any) {
	text := fmt.tprintf(format, ..args)
	if b.d == nil {
		append(&b.lines, text)
		return
	}
	log.infof("template %s on %s%s: %s", b.def.name, b.d.cfg.providers[b.provider].name, on_node(b.node), text)
	{
		sync.guard(&b.d.mu)
		delete(b.step)
		b.step = strings.clone(text)
	}
	build_output(b, fmt.tprintf("[%4ds] %s\n", int(time.duration_seconds(time.since(b.started))), text))
}

// build_output adds to the build's log what the platform or the machine wrote.
build_output :: proc(b: ^Build, text: string) {
	if b.d == nil {
		append(&b.lines, text)
		return
	}
	if b.logged >= BUILD_LOG_MAX || text == "" {
		return
	}
	out := text
	if b.logged + len(out) > BUILD_LOG_MAX {
		out = fmt.tprintf("%s\n(the rest of the output is left out)\n", truncate(out, BUILD_LOG_MAX - b.logged))
		b.logged = BUILD_LOG_MAX
	} else {
		b.logged += len(out)
	}
	record(b.d, Build_Output{handle = b.handle, text = out})
}

// build_stopped: whether the build is to give up. A provider's build asks before each step and
// while it waits.
build_stopped :: proc(b: ^Build) -> bool {
	return sync.atomic_load(&b.stop)
}

// build_machine names the machine the build works on, before it is made: from then on the main
// loop knows it is no leftover.
build_machine :: proc(b: ^Build, id: string) {
	if b.d == nil {
		return
	}
	sync.guard(&b.d.mu)
	delete(b.machine)
	b.machine = strings.clone(id)
}

// build_lock: held while a build chooses an id and makes its machine, like a job's clone
// (Daemon.clone_mu): an id is not reserved until the machine exists.
build_lock :: proc(b: ^Build) {
	if b.d != nil {
		sync.mutex_lock(&b.d.clone_mu)
	}
}

build_unlock :: proc(b: ^Build) {
	if b.d != nil {
		sync.mutex_unlock(&b.d.clone_mu)
	}
}

// build_wait sleeps, and says whether the build goes on (false: it was stopped).
build_wait :: proc(b: ^Build, d: time.Duration) -> bool {
	if b.quick {
		return !build_stopped(b)
	}
	end := time.time_add(time.now(), d)
	for !build_stopped(b) {
		rest := time.diff(time.now(), end)
		if rest <= 0 {
			return true
		}
		time.sleep(min(rest, 250 * time.Millisecond))
	}
	return false
}

BUILD_STOPPED :: "the build was stopped"

// ---- the main loop's side ----

// Build_Snapshot: the builds that ran when a tick began, taken before the providers are listed
// (see run_tick on launches). Temp-allocated.
Build_Snapshot :: struct {
	machines: map[string]bool, // machine keys
	targets:  map[string]bool, // target keys
}

builds_snapshot :: proc(d: ^Daemon) -> (s: Build_Snapshot) {
	sync.guard(&d.mu)
	s.machines = make(map[string]bool, len(d.builds), context.temp_allocator)
	s.targets = make(map[string]bool, len(d.builds), context.temp_allocator)
	for b in d.builds {
		s.targets[target_key(b.def.name, d.cfg.providers[b.provider].name, b.node)] = true
		if b.machine != "" {
			s.machines[machine_key(d, b.provider, b.machine)] = true
		}
		if b.trial != "" {
			s.machines[machine_key(d, b.provider, b.trial)] = true
		}
	}
	return
}

// builds_running: how many builds run. The caller holds d.mu.
builds_running :: proc(d: ^Daemon) -> int {
	return len(d.builds)
}

// server_offset: what the server's clock is ahead of UTC, in seconds. Main thread only.
server_offset :: proc(d: ^Daemon, at: i64) -> i64 {
	if !d.zone_loaded {
		d.zone_loaded = true
		loaded: bool
		if d.zone.region, loaded = timezone.region_load("local"); !loaded {
			log.warnf("the server's time zone can't be read: warm_hours and the schedules of templates go by UTC")
		}
	}
	return local(d.zone, at) - at
}

// last_build is when a definition's newest template on a provider's node was built, also if it was set
// aside; 0 if there is none.
last_build :: proc(machines: []Machine, definition, node: string) -> (built: i64) {
	for m in machines {
		if name, at := template_of(m) or_continue; name == definition && m.node == node {
			built = max(built, at)
		}
	}
	return
}

// template_listed: whether the platform's list has a template with all that last_build goes by.
@(private = "file")
template_listed :: proc(machines: []Machine, definition, node, id: string) -> bool {
	for m in machines {
		if name, _ := template_of(m) or_continue; m.id == id && m.node == node {
			return name == definition
		}
	}
	return false
}

// newest_template finds the template of a definition on a provider's node that pools use: the newest
// finished one that nobody set aside.
newest_template :: proc(machines: []Machine, definition, node: string) -> (id: string, built: i64, found: bool) {
	for m in machines {
		name, at := template_of(m) or_continue
		if name == definition && m.node == node && !template_rejected(m.tags) && (!found || at >= built) {
			id, built, found = m.id, at, true
		}
	}
	return
}

// builds_tick does a tick's work on templates: stops, starts and cleans up. tp is what the
// providers listed; before is from before they were asked.
builds_tick :: proc(d: ^Daemon, tp: []Tick_Provider, before: Build_Snapshot) {
	now := time.now()
	unix := time.time_to_unix(now)

	// What the web interface asked for since the last tick.
	asks: []Build_Ask
	removals := make(map[string]string, 2, context.temp_allocator) // template key -> user
	stops := make(map[string]string, 2, context.temp_allocator) // build handle -> user
	if d.shared != nil {
		s := d.shared
		sync.guard(&s.mu)
		asks = slice.clone(s.build_asks[:], context.temp_allocator)
		for &a in asks {
			a = Build_Ask{strings.clone(a.definition, context.temp_allocator), strings.clone(a.provider, context.temp_allocator), strings.clone(a.node, context.temp_allocator), strings.clone(a.user, context.temp_allocator)}
		}
		for key, r in s.template_removals {
			removals[strings.clone(key, context.temp_allocator)] = strings.clone(r.user, context.temp_allocator)
		}
		for handle, user in s.build_stops {
			stops[strings.clone(handle, context.temp_allocator)] = strings.clone(user, context.temp_allocator)
			delete(handle)
			delete(user)
		}
		clear(&s.build_stops)
	}

	// The builds that run, by target and by place: one build at a time on a node or host.
	// A restart waits for the builds (restart_due). The web interface asks for none while one
	// runs, so this is a build that started in the same moment: it gives way, and is due again
	// after the restart.
	may_start := !d.once && !restart_wanted(d)
	sync.mutex_lock(&d.mu)
	for b in d.builds {
		user, wanted := stops[b.handle]
		if (wanted || !may_start) && !sync.atomic_load(&b.stop) {
			log.infof("template %s on %s%s: %s", b.def.name, d.cfg.providers[b.provider].name, on_node(b.node), fmt.tprintf("%q stops the build", user) if wanted else "stopping the build for the restart")
			sync.atomic_store(&b.stop, true)
		}
	}
	running := make(map[string]^Build, len(d.builds), context.temp_allocator) // target key ->
	busy := make(map[string]bool, len(d.builds), context.temp_allocator) // "<provider>/<node>"
	current := make(map[string]bool, len(d.builds), context.temp_allocator) // machine keys
	for b in d.builds {
		pr := d.cfg.providers[b.provider].name
		running[target_key(b.def.name, pr, b.node)] = b
		busy[strings.concatenate({pr, "/", b.node}, context.temp_allocator)] = true
		if b.machine != "" {
			current[machine_key(d, b.provider, b.machine)] = true
		}
		if b.trial != "" {
			current[machine_key(d, b.provider, b.trial)] = true
		}
	}
	failures := make(map[string]Build_Failure, len(d.build_failed), context.temp_allocator)
	for k, f in d.build_failed {
		c := f
		c.err = strings.clone(f.err, context.temp_allocator)
		failures[strings.clone(k, context.temp_allocator)] = c
	}
	done := make(map[string]string, len(d.build_done), context.temp_allocator) // target key -> the template made there a moment ago
	for k, b in d.build_done {
		if time.diff(b.at, now) < BUILD_SEEN_WAIT {
			done[strings.clone(k, context.temp_allocator)] = strings.clone(b.id, context.temp_allocator)
		}
	}
	steps := make(map[string]string, len(d.builds), context.temp_allocator) // target key -> step
	for k, b in running {
		steps[k] = strings.clone(b.step, context.temp_allocator)
	}
	sync.mutex_unlock(&d.mu)

	settled := make([]bool, len(asks), context.temp_allocator) // asks that need not wait for a later tick
	targets := make([dynamic]Target_View, 0, 8, context.temp_allocator)
	for def in d.cfg.definitions {
		for pi in def.providers {
			pr := &d.cfg.providers[pi]
			for node in definition_nodes(def, pr) {
				key := target_key(def.name, pr.name, node)
				t := Target_View{definition = def.name, base = def.base.name, provider = pr.name, node = node, schedule = rebuild_text(def.rebuild)}
				if tp[pi].ok {
					t.template, t.built, _ = newest_template(tp[pi].machines, def.name, node)
					last := last_build(tp[pi].machines, def.name, node)
					t.next = rebuild_next(def.rebuild, last, server_offset(d, last))
				}
				if f, failed := failures[key]; failed {
					t.failed, t.failed_at, t.retry_at = f.err, f.at, f.until
				}
				asked, by := false, ""
				for a in asks {
					if a.definition == def.name && a.provider == pr.name && a.node == node {
						asked, by = true, a.user
					}
				}
				started := false
				if b, building := running[key]; building {
					t.building, t.step, t.since, t.stopping = b.handle, steps[key], b.started, sync.atomic_load(&b.stop)
					started = true // someone who asks for a build that runs has it
				} else if key in before.targets {
					// Its build ended while this tick listed the machines: the list may not have
					// the new template yet, and without it another build would seem due.
				} else if may_start && tp[pi].ok && !busy[strings.concatenate({pr.name, "/", node}, context.temp_allocator)] {
					due := t.next != 0 && unix >= t.next && time.diff(now, t.retry_at) <= 0
					if id, made := done[key]; due && made {
						// Proxmox's list says only some seconds later that a machine is a template.
						due = template_listed(tp[pi].machines, def.name, node, id)
					}
					place, need := Mem_Place{pi, node}, build_memory(pr, def)
					if (asked || due) && !memory_fits(d, place, need) {
						t.waits = memory_short(d, {place, need})
						memory_want(d, {{place, need}})
					} else if asked || due {
						memory_take(d, place, need)
						busy[strings.concatenate({pr.name, "/", node}, context.temp_allocator)] = true
						made := build_start(d, def, pi, node, by)
						t.building, t.since, t.step = made.handle, made.started, "starting"
						started = true
					}
				}
				// An ask waits while its place is busy or its provider does not answer.
				for a, i in asks {
					if a.definition == def.name && a.provider == pr.name && a.node == node {
						settled[i] = started || !may_start
					}
				}
				append(&targets, t)
			}
		}
	}
	d.view.targets = targets[:]
	if d.shared != nil && len(asks) > 0 {
		// The web thread only adds to the end, so the first ones are still those copied above.
		s := d.shared
		sync.guard(&s.mu)
		kept := 0
		for a, i in s.build_asks {
			known := false
			for t in targets {
				known |= i < len(asks) && t.definition == a.definition && t.provider == a.provider && t.node == a.node
			}
			if i < len(asks) && (settled[i] || !known) {
				build_ask_free(a)
				continue
			}
			s.build_asks[kept] = a
			kept += 1
		}
		resize(&s.build_asks, kept)
	}

	marked := make([]bool, len(d.cfg.providers), context.temp_allocator)
	if !d.once {
		// Going back comes first: what pools go back to must not be removed in the same breath.
		marked = mark_templates(d, tp, removals)
		tidy_templates(d, tp, removals, marked)
		remove_leftovers(d, tp, before, current)
	}
	if d.shared != nil {
		// A removal that could be looked at is settled, whatever came of it.
		sync.guard(&d.shared.mu)
		for key in removals {
			provider, _, _ := strings.partition(key, "/")
			for pr, i in d.cfg.providers {
				if pr.name == provider && tp[i].ok && !marked[i] {
					if r, found := d.shared.template_removals[key]; found {
						key_drop(&d.shared.template_removals, key)
						delete(r.user)
					}
				}
			}
		}
	}
}

// build_ask notes that someone wants a build. Web thread; the caller holds s.mu.
build_ask :: proc(s: ^Shared_Snapshot, definition, provider, node, user: string) {
	for a in s.build_asks {
		if a.definition == definition && a.provider == provider && a.node == node {
			return
		}
	}
	append(&s.build_asks, Build_Ask{strings.clone(definition), strings.clone(provider), strings.clone(node), strings.clone(user)})
}

// build_stop_ask notes that someone stops a build. Web thread; the caller holds s.mu.
build_stop_ask :: proc(s: ^Shared_Snapshot, handle, user: string) {
	if handle not_in s.build_stops {
		s.build_stops[strings.clone(handle)] = strings.clone(user)
	}
}

// builds_stop_all stops every build and drops the ones that wait. Web thread; the caller holds
// s.mu. It says how many that were.
builds_stop_all :: proc(s: ^Shared_Snapshot, user: string) -> (n: int) {
	n = len(s.build_asks)
	for a in s.build_asks {
		build_ask_free(a)
	}
	clear(&s.build_asks)
	if s.cur != nil {
		for t in s.cur.targets {
			if t.building != "" {
				build_stop_ask(s, t.building, user)
				n += 1
			}
		}
	}
	return
}

// builds_active: how many builds run or wait to. While any does, the configuration stays as it
// is: saving it restarts OrcJo. The caller holds s.mu.
builds_active :: proc(s: ^Shared_Snapshot) -> (n: int) {
	n = len(s.build_asks)
	if s.cur != nil {
		for t in s.cur.targets {
			n += int(t.building != "")
		}
	}
	return
}

// template_removal_ask notes that someone wants a template removed. Web thread; the caller holds
// s.mu.
template_removal_ask :: proc(s: ^Shared_Snapshot, key, user: string) {
	if key not_in s.template_removals {
		key_put(&s.template_removals, key, Template_Removal{user = strings.clone(user), at = time.now()})
	}
}

build_ask_free :: proc(a: Build_Ask) {
	delete(a.definition)
	delete(a.provider)
	delete(a.node)
	delete(a.user)
}

// rebuild_text puts a schedule into words, or "" for none. A time of day is by the server's clock, and
// says so: the pages show every other time by the browser's.
rebuild_text :: proc(r: Rebuild) -> string {
	days := [?]string{"Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"}
	switch {
	case r.by_clock && r.day >= 0:
		return fmt.tprintf("every %s at %02d:%02d by the server's clock", days[r.day], r.minute / 60, r.minute % 60)
	case r.by_clock:
		return fmt.tprintf("every day at %02d:%02d by the server's clock", r.minute / 60, r.minute % 60)
	case r.every > 0 && r.every % 86400 == 0:
		return fmt.tprintf("every %d days", r.every / 86400) if r.every > 86400 else "every day"
	case r.every > 0:
		return fmt.tprintf("every %d hours", r.every / 3600) if r.every > 3600 else "every hour"
	}
	return ""
}

// build_start makes a build and its thread. Main thread only.
build_start :: proc(d: ^Daemon, def: Definition, provider: int, node, user: string) -> ^Build {
	r: [4]u8
	crypto.rand_bytes(r[:])
	b := new(Build)
	b^ = Build{d = d, def = def, provider = provider, node = node, handle = fmt.aprintf("%02x%02x%02x%02x", r[0], r[1], r[2], r[3]), why = strings.clone(user), started = time.now()}
	b.step = strings.clone("starting")
	pr := d.cfg.providers[provider].name
	{
		sync.guard(&d.mu)
		append(&d.builds, b)
		// Someone who asks does not wait for the schedule's next try.
		if f, failed := d.build_failed[target_key(def.name, pr, node)]; failed && user != "" {
			f.until = {}
			d.build_failed[target_key(def.name, pr, node)] = f
		}
	}
	log.infof("template %s: building on %s%s (%s)", def.name, pr, on_node(node), fmt.tprintf("asked for by %q", user) if user != "" else "it is due")
	record(d, Build_Started{handle = b.handle, definition = def.name, provider = pr, node = node, why = user})
	thread.create_and_start_with_poly_data(b, build_run, self_cleanup = true)
	return b
}

// build_run is a build's thread.
build_run :: proc(b: ^Build) {
	context.logger = g_logger
	d := b.d
	pr := &d.cfg.providers[b.provider]
	id, err := pr.type.build(pr, b)
	result := Build_Result.Ok
	switch {
	case err != "" && build_stopped(b):
		result, err = .Stopped, BUILD_STOPPED
		build_log(b, "stopped")
	case err != "":
		result = .Failed
		build_log(b, "failed: %s", err)
	case:
		build_log(b, "template %s is ready", id)
	}
	record(d, Build_Ended{handle = b.handle, template = id, result = result, err = err})
	key := target_key(b.def.name, pr.name, b.node)
	{
		sync.guard(&d.mu)
		for other, i in d.builds {
			if other == b {
				unordered_remove(&d.builds, i)
				break
			}
		}
		if result == .Ok {
			if last, found := d.build_done[key]; found {
				delete(last.id)
			}
			key_put(&d.build_done, key, Build_Done{strings.clone(id), time.now()})
		}
		old, had := d.build_failed[key]
		if had {
			delete(old.err)
		}
		switch {
		case result == .Failed:
			f := Build_Failure{count = old.count + 1, at = time.now(), err = strings.clone(err), failing = true}
			wait := BUILD_RETRY
			for _ in 1 ..< f.count {
				wait = min(2 * wait, BUILD_RETRY_MAX)
			}
			f.until = time.time_add(f.at, wait)
			key_put(&d.build_failed, key, f)
		case result == .Stopped && !restart_wanted(d):
			key_put(&d.build_failed, key, Build_Failure{at = time.now(), until = time.time_add(time.now(), BUILD_STOP_HOLD), failing = old.failing})
		case had:
			key_drop(&d.build_failed, key)
		}
	}
	delete(b.handle)
	delete(b.why)
	delete(b.machine)
	delete(b.trial)
	delete(b.step)
	free(b)
	free_all(context.temp_allocator)
}

// tidy_templates removes the templates that a newer one has replaced, beyond the `keep` newest
// of them, and those someone asked to have removed. Only ever a template that carries a
// definition's tags, that no pool uses and that no machine is made from. One in a tick: a
// removal can take a while, and the jobs wait for the tick.
@(private = "file")
tidy_templates :: proc(d: ^Daemon, tp: []Tick_Provider, removals: map[string]string, marked: []bool) {
	in_use :: proc(d: ^Daemon, tp: []Tick_Provider, pi: int, m: Machine) -> bool {
		for p, i in d.cfg.pools {
			if p.provider != pi {
				continue
			}
			list := d.view.templates[i] if i < len(d.view.templates) else p.templates
			for t in list {
				if t.id == m.id && t.node == m.node {
					return true
				}
			}
			for t in p.templates { // named by its id
				if t.id == m.id && t.node == m.node {
					return true
				}
			}
		}
		for other in tp[pi].machines {
			if o, ok := parse_owned(other, pi); ok && o.template == m.id && o.node == m.node {
				return true
			}
		}
		return false
	}
	remove :: proc(d: ^Daemon, pi: int, m: Machine, why: string) {
		pr := &d.cfg.providers[pi]
		key := template_key(pr.name, m.node, m.id)
		log.infof("template %s on %s%s: %s; removing it", m.id, pr.name, on_node(m.node), why)
		if err := pr.type.remove_template(pr, m.node, m.id); err != "" {
			log.errorf("template %s on %s%s: removing it: %s", m.id, pr.name, on_node(m.node), err)
			key_put(&d.remove_failed, key, time.time_add(time.now(), REMOVE_RETRY))
		} else {
			key_drop(&d.remove_failed, key)
			key_put(&d.removed, key, time.now())
		}
	}

	for pr, pi in d.cfg.providers {
		if !tp[pi].ok || pr.type.remove_template == nil || marked[pi] { // marked: the next tick knows what pools use now
			continue
		}
		for m in tp[pi].machines {
			if _, _, tagged := template_of(m); !tagged {
				continue
			}
			if user, wanted := removals[template_key(pr.name, m.node, m.id)]; wanted && !in_use(d, tp, pi, m) {
				remove(d, pi, m, fmt.tprintf("%q asked for it in the web interface", user))
				return
			}
		}
	}
	// A machine that is being made right now may be from a template that was the newest a moment
	// ago, and is not in the list yet: leave that provider's templates alone until it is.
	making := make([]bool, len(d.cfg.providers), context.temp_allocator)
	{
		sync.guard(&d.mu)
		for _, l in d.launching {
			if p, ok := pool_by_name(d.cfg.pools, l.pool); ok {
				making[p.provider] = true
			}
		}
		for pool, n in d.filling {
			if p, ok := pool_by_name(d.cfg.pools, pool); ok && n > 0 {
				making[p.provider] = true
			}
		}
	}
	for def in d.cfg.definitions {
		for pi in def.providers {
			pr := &d.cfg.providers[pi]
			if !tp[pi].ok || pr.type.remove_template == nil || making[pi] || marked[pi] {
				continue
			}
			for node in definition_nodes(def, pr) {
				old := make([dynamic]Machine, 0, 4, context.temp_allocator)
				rejected := make([dynamic]Machine, 0, 2, context.temp_allocator)
				for m in tp[pi].machines {
					if name, _, ok := template_of(m); ok && name == def.name && m.node == node {
						append(&rejected if template_rejected(m.tags) else &old, m)
					}
				}
				built :: proc(m: Machine) -> i64 {
					_, at, _ := template_of(m)
					return at
				}
				slice.sort_by(old[:], proc(a, b: Machine) -> bool {return built(a) > built(b)})
				// One that was set aside does not count for `keep`, and goes once there is a newer one.
				extra := make([dynamic]Machine, 0, 4, context.temp_allocator)
				append(&extra, ..old[min(1 + def.keep, len(old)):])
				for m in rejected {
					if len(old) > 0 && built(old[0]) > built(m) {
						append(&extra, m)
					}
				}
				for m in extra {
					if again, failed := d.remove_failed[template_key(pr.name, m.node, m.id)]; failed && time.diff(time.now(), again) > 0 {
						continue // it could not be removed a moment ago
					}
					if !in_use(d, tp, pi, m) {
						remove(d, pi, m, "newer ones have replaced it")
						return
					}
				}
			}
		}
	}
}

// remove_leftovers removes machines that carry build tags and that no build is working on: a
// crash or a restart left them. That can be a template whose test had not ended. Only one that was
// already seen so in the tick before, so that a list a moment old can't make a build's machine look
// left behind.
@(private = "file")
remove_leftovers :: proc(d: ^Daemon, tp: []Tick_Provider, before: Build_Snapshot, current: map[string]bool) {
	seen := make(map[string]bool, 2, context.temp_allocator)
	for t, pi in tp {
		if !t.ok {
			// What was seen there stays as it is.
			for key in d.build_leftovers {
				if strings.has_prefix(key, fmt.tprintf("%s/", d.cfg.providers[pi].name)) {
					seen[key] = true
				}
			}
			continue
		}
		for m in t.machines {
			if has_template_tag(m.tags) || !has_build_tag(m.tags) { // one that is a template already may still be in its test
				continue
			}
			key := machine_key(d, pi, m.id)
			if key in before.machines || key in current {
				continue
			}
			seen[key] = true
			if key not_in d.build_leftovers {
				continue
			}
			log.warnf("machine %s%s was left behind by a template build; removing it", key, on_node(m.node))
			destroy_vm(d, pi, m.node, m.id, m.status == "running")
			d.view.destroyed[key] = true
		}
	}
	gone := make([dynamic]string, 0, 2, context.temp_allocator)
	for key in d.build_leftovers {
		if key not_in seen {
			append(&gone, key)
		}
	}
	for key in gone {
		key_drop(&d.build_leftovers, key)
	}
	for key in seen {
		key_put(&d.build_leftovers, key, true)
	}
}
