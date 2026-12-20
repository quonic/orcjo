package orcjo

// What the web interface shows of the daemon. At the end of each tick the main loop copies what
// it saw into a Snapshot and puts it in Daemon.shared; the web thread reads the latest one. So a
// page never waits for Forgejo or a provider, and never touches the daemon's own maps.

import "base:runtime"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

Shared_Snapshot :: struct {
	mu:            sync.Mutex, // guards the next four: hold it while reading what they point to
	cur:           ^Snapshot, // nil until the first tick ends
	restart_at:    time.Time, // when the web interface asked for a restart ({} if it has not)
	paused:        map[string]Pause, // pool -> (keys heap-owned); see actions.odin
	removals:      map[string]Removal, // machine key -> (keys heap-owned)
	build_asks:    [dynamic]Build_Ask, // builds asked for since the last tick (builds.odin)
	build_stops:   map[string]string, // build handle -> the user who stops it (both heap-owned)
	template_removals: map[string]Template_Removal, // template key -> (keys heap-owned)
	template_marks: map[string]Template_Mark, // template key -> (keys heap-owned); template_trial.odin
	started:       time.Time,
	poll_interval: int, // seconds
	forgejo_url:   string, // without a / at the end
}

// Snapshot and everything in it live in its own arena.
Snapshot :: struct {
	arena:           virtual.Arena,
	at:              time.Time, // when the tick ended
	took:            time.Duration,
	forgejo_checked: bool, // false when no provider answered: the tick then ends before it asks Forgejo
	forgejo_err:     string, // "" if every job list could be read
	forgejo_ok_at:   time.Time, // when they last could ({} if never)
	providers:       []Provider_View, // in the order of Config.providers
	pools:           []Pool_View, // in the order of Config.pools
	machines:        []Machine_View, // by pool, then state, then key
	templates:       []Template_View, // by definition, then where, the newest first
	jobs:            []Job_View, // jobs no runner has taken yet
	jobs_left_out:   int, // more of them that no pool can run (limit_unserved)
	targets:         []Target_View, // where templates are built: by definition, then provider, then node
}

Provider_View :: struct {
	name, type: string,
	err:        string, // why it could not be listed, or ""
	ok_at:      time.Time, // when it last answered ({} if it never has)
	machines:   int, // OrcJo's machines there
	memory:     string, // what they use of max_memory, or "" without a limit
}

Pool_View :: struct {
	name, provider: string,
	provider_ok:    bool, // if not, the counts only cover what OrcJo is making right now
	os:             Os_Kind,
	labels:         []string,
	scope:          string,
	max:            int,
	warm_want:      int,
	warm_hours:     string, // when it keeps warm machines, if that is not now
	jobs:           int, // machines running a job
	starting:       int, // machines being made, for a job or to keep warm
	warm:           int, // machines ready and waiting
	kept:           int, // machines that failed and are kept for a look
	failing:        bool, // a launch failed in the last POOL_FAILED_HOLD
	no_template:    bool, // its provider answers, but has nothing to clone: no template is built for what it names
	definitions:    []string, // what it names, as written (@name, node:@name)
}

Template_State :: enum {
	Used, // a pool clones from it
	Replaced, // no pool does, since a newer template of its definition is on the same node
	Unused, // no pool names it or its definition
	Rejected, // someone set it aside, and no pool names it by its id
}

Template_View :: struct {
	id:         string,
	provider:   string,
	node:       string,
	definition: string, // "" if it was built for none
	built:      i64, // unix time; 0 if not known
	state:      Template_State,
	pools:      [dynamic]string, // the pools that clone from it
	machines:   int, // OrcJo's machines made from it
	rejected:   bool, // someone set it aside
	before:     string, // the template pools go back to if this one is set aside, or ""
}

Machine_State :: enum {
	Running, // has its job
	Starting, // being made for a job, or being handed one
	Warm, // waiting for a job
	Warming, // being made to wait for a job
	Stopped, // done; the next poll removes it
	Kept, // failed at its job, and kept for a look
}

Machine_View :: struct {
	id:       string, // "" while the machine does not exist yet
	provider: string,
	node:     string,
	pool:     string,
	state:    Machine_State,
	seconds:  i64, // on its job, or up if it has none; for a kept machine, until it goes
	job_id:   i64, // 0 if unknown
	handle:   string, // its job's, or "" if it has none
	waiting:  bool, // its job has not started
	repo:     string, // "owner/name", or "" if unknown
}

Job_State :: enum {
	Waiting, // for a free slot, or for a provider to answer
	Starting, // a machine is on its way
	Retrying, // its last launch failed; another follows after RETRY_BACKOFF
	Unserved, // no pool can run it
}

Job_View :: struct {
	id:      i64,
	name:    string,
	url:     string,
	labels:  []string,
	state:   Job_State,
	paused:  bool, // every pool that could run it is paused
	why:     string, // why it has no machine, or "" if that is not known
	repo:    string, // "owner/name", or "" if unknown
}

// Tick_View collects what run_tick saw, for publish. Everything in it is temp-allocated.
Tick_View :: struct {
	start:      time.Time,
	providers:  []Tick_Provider,
	all_listed: bool, // every provider listed its machines
	checked:    bool, // Forgejo was asked for jobs
	jobs_known: bool, // and every scope's list could be read
	scope_jobs: []Scope_Jobs,
	jobs:       []Scoped_Job,
	templates:  [][]Template, // per pool, in the order of Config.pools: what it clones from in this tick
	destroyed:  map[string]bool, // keys of the machines this tick destroyed
	leaving:    map[string]bool, // keys of the machines whose last words are read, before they go
	repo_use:   map[Repo_Use]int, // job machines, those being made included
	kept:       map[string]Kept, // what was kept when the tick began, by machine key
	paused:     map[string]bool, // pools that are paused
	warm_off:   []bool, // per pool, in the order of Config.pools: it is outside its warm_hours
	unserved_left_out: int, // jobs no pool can run that are not in jobs
	memory:     map[Mem_Place]i64, // what OrcJo's machines use, where max_memory is set; main loop only (memory.odin)
	memory_wants: [dynamic][]Mem_Need, // what waits for memory, each with the places that would do
	why:        map[string]string, // waiting job -> why no pool took it in this tick
	targets:    []Target_View, // where templates are built, and how that stands
}

shared_make :: proc(cfg: Config) -> ^Shared_Snapshot {
	s := new(Shared_Snapshot)
	s.started = time.now()
	s.poll_interval = cfg.poll_interval
	s.forgejo_url = strings.trim_right(cfg.forgejo_url, "/")
	s.paused = make(map[string]Pause)
	s.removals = make(map[string]Removal)
	s.build_stops = make(map[string]string)
	s.template_removals = make(map[string]Template_Removal)
	s.template_marks = make(map[string]Template_Mark)
	return s
}

// publish replaces the shared snapshot with one of this tick. Main thread only.
publish :: proc(d: ^Daemon, v: ^Tick_View) {
	if d.shared == nil {
		return
	}
	learn_repo_name(d, v)
	snap := snapshot_make(d, v)
	sync.mutex_lock(&d.shared.mu)
	old := d.shared.cur
	d.shared.cur = snap
	removals_settle(d, d.shared, v)
	sync.mutex_unlock(&d.shared.mu)
	snapshot_free(old)
}

snapshot_free :: proc(s: ^Snapshot) {
	if s != nil {
		virtual.arena_destroy(&s.arena)
		free(s)
	}
}

// learn_repo_name looks up the name of one repository that has a machine or a waiting job, and no
// known name. One per tick at most, so the pages cost Forgejo next to nothing.
@(private = "file")
learn_repo_name :: proc(d: ^Daemon, v: ^Tick_View) {
	if !v.checked {
		return
	}
	for tp, pi in v.providers {
		for m in tp.machines {
			o, ok := parse_owned(m, pi)
			if !ok || o.repo_id == 0 || o.repo_id in d.repo_names {
				continue
			}
			repo_name(d, o.repo_id)
			return
		}
	}
	// Jobs a pool may run go first. Not always the same one: it may be one that can't be looked up.
	served := make([dynamic]i64, 0, 8, context.temp_allocator)
	unserved := make([dynamic]i64, 0, 8, context.temp_allocator)
	for j in v.jobs {
		if j.repo_id != 0 && j.repo_id not_in d.repo_names {
			append(&served if len(find_pools(d.cfg.pools, j.scopes[:], j.runs_on, nil)) > 0 else &unserved, j.repo_id)
		}
	}
	if len(served) > 0 && (d.tick % 4 != 0 || len(unserved) == 0) {
		repo_name(d, served[d.tick % len(served)])
	} else if len(unserved) > 0 {
		repo_name(d, unserved[d.tick / 4 % len(unserved)])
	}
}

@(private = "file")
snapshot_make :: proc(d: ^Daemon, v: ^Tick_View) -> ^Snapshot {
	s := new(Snapshot)
	a := virtual.arena_allocator(&s.arena)
	copy_list :: proc(list: []string, a: runtime.Allocator) -> []string {
		out := make([]string, len(list), a)
		for l, i in list {
			out[i] = strings.clone(l, a)
		}
		return out
	}

	s.forgejo_checked = v.checked
	s.forgejo_ok_at = d.forgejo_ok_at
	for sj in v.scope_jobs {
		if !sj.ok {
			s.forgejo_err = strings.clone(sj.err, a)
		}
	}

	s.providers = make([]Provider_View, len(d.cfg.providers), a)
	for pr, i in d.cfg.providers {
		s.providers[i] = Provider_View{name = pr.name, type = pr.type.name, err = strings.clone(v.providers[i].err, a), ok_at = d.provider_ok_at[i], memory = strings.clone(memory_text(d, i), a) if v.providers[i].ok else ""}
	}

	machines := make([dynamic]Machine_View, 0, 16, a)
	now := time.now()
	{
		// After scheduling, so this includes the launches and refills the tick started.
		sync.guard(&d.mu)

		claimed := make(map[string]bool, len(d.launching), context.temp_allocator) // machines that launches work on
		for _, l in d.launching {
			if l.machine != "" {
				claimed[l.machine] = true
			}
		}
		shown := make(map[string]bool, len(d.launching), context.temp_allocator) // launches with a machine in the list
		waiting := make(map[string]bool, len(v.jobs), context.temp_allocator)
		for j in v.jobs {
			waiting[j.key] = true
		}
		warming := make(map[string]int, len(d.filling), context.temp_allocator) // pool -> refills with a machine in the list
		for tp, pi in v.providers {
			pr := d.cfg.providers[pi]
			for m in tp.machines {
				key := machine_key(d, pi, m.id)
				o, ok := listed_owned(d, v, m, pi)
				if !ok || key in v.destroyed {
					continue
				}
				s.providers[pi].machines += 1
				mv := Machine_View {
					id       = strings.clone(o.id, a),
					provider = pr.name,
					node     = strings.clone(o.node, a),
					pool     = strings.clone(o.pool, a),
					seconds  = job_age(o, time.time_to_unix(now)),
					job_id   = o.job_id,
					handle   = strings.clone(o.handle, a),
					waiting  = !o.warm && !o.kept && o.handle in waiting,
					repo     = strings.clone(d.repo_names[o.repo_id], a),
				}
				switch {
				case !o.warm && !o.kept && o.handle in d.launching:
					mv.state = .Starting
					shown[o.handle] = true
				case key in claimed: // a warm machine a job has just taken
					mv.state = .Starting
					for h, l in d.launching {
						if l.machine == key {
							shown[h] = true
						}
					}
				case key in d.filling_vms:
					mv.state = .Warming
					warming[o.pool] += 1
				case o.kept:
					mv.state = .Kept
					mv.seconds = max(0, o.until - time.time_to_unix(now))
				case o.status != "running":
					mv.state = .Stopped
				case o.warm:
					mv.state = .Warm
				case:
					mv.state = .Running
				}
				append(&machines, mv)
			}
		}
		// Launches and refills whose machine is not in the list (yet).
		for h, l in d.launching {
			if h not_in shown {
				append(&machines, making(d, l.pool, .Starting))
			}
		}
		for pool, n in d.filling {
			for _ in 0 ..< n - warming[pool] {
				append(&machines, making(d, pool, .Warming))
			}
		}

		s.pools = make([]Pool_View, len(d.cfg.pools), a)
		for p, i in d.cfg.pools {
			failed, found := d.pool_failed[p.name]
			s.pools[i] = Pool_View {
				name        = p.name,
				provider    = d.cfg.providers[p.provider].name,
				provider_ok = v.providers[p.provider].ok,
				os          = p.os,
				labels      = p.labels,
				scope       = p.scope,
				max         = p.max,
				warm_want   = 0 if v.warm_off[i] else p.warm,
				warm_hours  = strings.clone(warm_hours_text(p.warm_hours), a) if v.warm_off[i] && p.warm > 0 else "",
				failing     = found && time.diff(failed, now) < POOL_FAILED_HOLD,
				no_template = v.providers[p.provider].ok && i < len(v.templates) && len(v.templates[i]) == 0,
				definitions = make([]string, len(p.named), a),
			}
			for ref, j in p.named {
				s.pools[i].definitions[j] = strings.concatenate({ref.node, ":@" if ref.node != "" else "@", ref.name}, a)
			}
		}

		s.jobs_left_out = v.unserved_left_out
		s.jobs = make([]Job_View, len(v.jobs), a)
		for j, i in v.jobs {
			state := Job_State.Waiting
			why := v.why[j.key]
			could := find_pools(d.cfg.pools, j.scopes[:], j.runs_on, nil)
			switch {
			case j.key in d.launching:
				state = .Starting
			case j.key in d.backoff:
				state = .Retrying
				why = d.backoff[j.key].err
			case has_machine(d, v, j.key):
				state = .Starting // delivered; its runner has yet to take the job
			case len(could) == 0 && v.jobs_known: // else the list of a scope with such a pool may be missing
				state = .Unserved
				why = no_pool_reason(d.cfg.pools, j.scopes[:], j.runs_on)
			}
			s.jobs[i] = Job_View {
				id     = j.id,
				name   = strings.clone(j.name, a),
				url    = strings.clone(j.html_url, a),
				labels = copy_list(j.runs_on, a),
				state  = state,
				paused = state != .Starting && len(could) > 0 && len(not_paused(d.cfg.pools, could, v.paused)) == 0,
				why    = strings.clone(why, a),
				repo   = strings.clone(d.repo_names[j.repo_id], a),
			}
		}
	}

	for m in machines {
		p := pool_view(s.pools, m.pool)
		if p == nil {
			continue
		}
		switch m.state {
		case .Running: p.jobs += 1
		case .Starting, .Warming: p.starting += 1
		case .Warm: p.warm += 1
		case .Kept: p.kept += 1
		case .Stopped:
		}
	}
	slice.sort_by(machines[:], proc(a, b: Machine_View) -> bool {
		if a.pool != b.pool {
			return a.pool < b.pool
		}
		if a.state != b.state {
			return a.state < b.state
		}
		return a.id < b.id
	})
	s.machines = machines[:]
	s.templates = template_views(d, v, a)
	s.targets = make([]Target_View, len(v.targets), a)
	for t, i in v.targets {
		c := t // the definition, its base, the provider and the node are the config's
		c.template = strings.clone(t.template, a)
		c.schedule = strings.clone(t.schedule, a)
		c.building = strings.clone(t.building, a)
		c.step = strings.clone(t.step, a)
		c.failed = strings.clone(t.failed, a)
		c.waits = strings.clone(t.waits, a)
		s.targets[i] = c
	}
	s.at = now
	s.took = time.diff(v.start, now)
	return s
}

// template_views lists every template: those the providers list, and those a pool names by id that
// no provider lists as one (on libvirt and Podman, one without template tags).
@(private = "file")
template_views :: proc(d: ^Daemon, v: ^Tick_View, a: runtime.Allocator) -> []Template_View {
	out := make([dynamic]Template_View, 0, 16, a)
	find :: proc(list: []Template_View, provider, node, id: string) -> ^Template_View {
		for &t in list {
			if t.provider == provider && t.node == node && t.id == id {
				return &t
			}
		}
		return nil
	}
	for tp, pi in v.providers {
		for m in tp.machines {
			if !m.template || (has_build_tag(m.tags) && !has_template_tag(m.tags)) { // not finished, or still in its test
				continue
			}
			definition, built, _ := parse_template_tags(m.tags)
			append(&out, Template_View{id = strings.clone(m.id, a), provider = d.cfg.providers[pi].name, node = strings.clone(m.node, a), definition = strings.clone(definition, a), built = built, rejected = template_rejected(m.tags), before = strings.clone(template_before(tp.machines, m) or_else "", a)})
		}
	}
	for p, i in d.cfg.pools {
		provider := d.cfg.providers[p.provider].name
		list := v.templates[i] if i < len(v.templates) else p.templates
		for t in list {
			tv := find(out[:], provider, t.node, t.id)
			if tv == nil {
				append(&out, Template_View{id = strings.clone(t.id, a), provider = provider, node = strings.clone(t.node, a)})
				tv = &out[len(out) - 1]
			}
			if tv.pools == nil {
				tv.pools = make([dynamic]string, 0, 2, a)
			}
			append(&tv.pools, p.name)
		}
	}
	for tp, pi in v.providers {
		for m in tp.machines {
			o, ok := parse_owned(m, pi)
			if !ok || o.template == "" || machine_key(d, pi, m.id) in v.destroyed {
				continue
			}
			if tv := find(out[:], d.cfg.providers[pi].name, o.node, o.template); tv != nil {
				tv.machines += 1
			}
		}
	}
	for &t in out {
		t.state = .Used if len(t.pools) > 0 else .Unused
		if t.state == .Used || t.definition == "" {
			continue
		}
		if t.rejected {
			t.state = .Rejected
			continue
		}
		for other in out {
			if other.provider == t.provider && other.node == t.node && other.definition == t.definition && !other.rejected && other.built > t.built {
				t.state = .Replaced
			}
		}
	}
	slice.sort_by(out[:], proc(a, b: Template_View) -> bool {
		switch {
		case a.definition != b.definition:
			return b.definition == "" || (a.definition != "" && a.definition < b.definition)
		case a.provider != b.provider:
			return a.provider < b.provider
		case a.node != b.node:
			return a.node < b.node
		case a.built != b.built:
			return a.built > b.built
		}
		return a.id < b.id
	})
	return out[:]
}

// making is the row of a machine that is being made and is not in its provider's list.
@(private = "file")
making :: proc(d: ^Daemon, pool: string, state: Machine_State) -> Machine_View {
	m := Machine_View{pool = pool, state = state}
	if p, ok := pool_by_name(d.cfg.pools, pool); ok {
		m.provider = d.cfg.providers[p.provider].name
		m.pool = p.name
	}
	return m
}

// has_machine: whether a listed machine has this job. A kept one does not, once that is settled.
has_machine :: proc(d: ^Daemon, v: ^Tick_View, handle: string) -> bool {
	for tp, pi in v.providers {
		for m in tp.machines {
			if o, ok := listed_owned(d, v, m, pi); ok && !o.warm && o.handle == handle && (!o.kept || owned_key(d, o) in v.leaving) {
				return true
			}
		}
	}
	return false
}

pool_view :: proc(pools: []Pool_View, name: string) -> ^Pool_View {
	for &p in pools {
		if p.name == name {
			return &p
		}
	}
	return nil
}
