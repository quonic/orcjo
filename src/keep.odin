package orcjo

// Keeping a machine that failed at its job for a while, for someone to look at (#44): a pool's
// keep_failed. Such a machine loses its runner first, so it can't take a job any more, and then gets
// tags that say until when it stays (kept_tags). The job is free to get another machine.
//
// It counts against the pool's max, so a pool keeps one at a time, and the configuration wants room
// for a second machine. max_lifetime holds for it too: the job's code may have run there.

import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:time"

KEEP_AT_LEAST :: 60 // seconds; for less, nobody could look
KEPT_GONE_HOLD :: 30 * time.Second // how long a list may show the tags of a kept machine that was destroyed

// Kept: a machine that is kept, or about to be. A provider's list may still show it with its old tags
// for a while, so the main loop goes by this too.
Kept :: struct {
	pool:   string, // the config's
	handle: string, // the job it failed at (heap)
	runner: i64, // the runner it had, 0 if not known: what tells it from a later machine with its id
	until:  i64, // unix time
	at:     time.Time, // when this was noted
}

// machine_keep makes a failed machine one that is kept, and returns until when, or 0 if it must go as
// usual. age: how long it has been on its job, in seconds. Any thread.
machine_keep :: proc(d: ^Daemon, pool: Pool, o: Owned_Vm, age: i64) -> (until: i64) {
	stay := min(i64(pool.keep_failed), i64(pool.max_lifetime) - age)
	if d.once || stay < KEEP_AT_LEAST {
		return 0
	}
	pr := &d.cfg.providers[o.provider]
	key := owned_key(d, o)
	until = time.time_to_unix(time.now()) + stay
	{
		sync.guard(&d.mu)
		for _, k in d.kept {
			if k.pool == pool.name {
				return 0 // one at a time
			}
		}
		kept_drop(d, key) // of an earlier machine with this id
		key_put(&d.kept, key, Kept{pool = pool.name, handle = strings.clone(o.handle), runner = o.runner_id, until = until, at = time.now()})
	}
	err: string
	if o.runner_id != 0 {
		err = fj_delete_runner(d.fj, pool.scope, o.runner_id)
	}
	if err == "" {
		description := fmt.tprintf("OrcJo: this machine failed at its job and is kept for a look.\nhandle: %s\nOrcJo removes it by itself.", o.handle)
		err = pr.type.set_tags(pr, o.node, o.id, kept_tags(pool.name, o.handle, o.job_id, o.repo_id, o.template, until), description)
	}
	if err != "" {
		log.warnf("vm %s: can't keep it: %s", key, err)
		sync.guard(&d.mu)
		kept_drop(d, key)
		return 0
	}
	log.infof("vm %s (pool %s, job %s): kept for %ds, for someone to look at", key, pool.name, o.handle, stay)
	return until
}

// kept_drop forgets a kept machine. The caller holds d.mu.
kept_drop :: proc(d: ^Daemon, key: string) {
	if k, found := d.kept[key]; found {
		delete(k.handle)
		key_drop(&d.kept, key)
	}
}

// kept_now copies what is kept for one tick (temp-allocated). The caller holds d.mu.
kept_now :: proc(d: ^Daemon) -> map[string]Kept {
	out := make(map[string]Kept, len(d.kept), context.temp_allocator)
	for key, k in d.kept {
		c := k
		c.handle = strings.clone(k.handle, context.temp_allocator)
		out[strings.clone(key, context.temp_allocator)] = c
	}
	return out
}

// listed_owned is parse_owned for this tick's list: it knows a kept machine that is still listed
// with the tags it had before. A later machine can have its id, and even its job: not its runner.
listed_owned :: proc(d: ^Daemon, v: ^Tick_View, m: Machine, provider: int) -> (o: Owned_Vm, ok: bool) {
	o = parse_owned(m, provider) or_return
	if o.warm || o.kept {
		return o, true
	}
	if k, found := v.kept[owned_key(d, o)]; found && k.handle == o.handle && k.runner == o.runner_id && k.runner != 0 {
		o.kept, o.until, o.runner_id = true, k.until, 0
	}
	return o, true
}

// tend_kept destroys kept machines whose time is over, or that nobody wants kept any more, and
// counts the others in in_use. claimed and filling_vms: machines that launches and refills work on,
// which count there. handles gets the jobs that can't have another machine yet, as their failed one is
// still being dealt with.
//
// The id of a machine that was just destroyed may be in use again, and a list that lags behind then
// gives the new machine the old one's tags. So for a while after that, such tags mean nothing.
tend_kept :: proc(d: ^Daemon, machines: []Owned_Vm, claimed, filling_vms: map[string]bool, in_use: ^map[string]int, handles: ^map[string]bool) {
	now := time.time_to_unix(time.now())
	for o in machines {
		key := owned_key(d, o)
		if key in claimed || key in filling_vms {
			continue
		}
		if at, found := d.kept_gone[key]; found && time.since(at) < KEPT_GONE_HOLD {
			in_use[o.pool] += 1 // whatever it is
			continue
		}
		if d.view.leaving[key] { // its runner may not be gone yet, and its last words are being read
			in_use[o.pool] += 1
			handles[o.handle] = true
			continue
		}
		p, known := pool_by_name(d.cfg.pools, o.pool)
		user, wanted := removal_of(d, o)
		reason: string
		switch {
		case wanted: reason = fmt.tprintf("removed by %s in the web interface", user)
		case !known: reason = "pool no longer configured"
		case p.provider != o.provider: reason = fmt.tprintf("pool %s now uses provider %s", p.name, d.cfg.providers[p.provider].name)
		case p.keep_failed == 0: reason = "its pool keeps no failed machines any more"
		case now >= o.until: reason = "it was kept long enough"
		case:
			in_use[o.pool] += 1
			sync.guard(&d.mu)
			if key not_in d.kept { // from before OrcJo started
				key_put(&d.kept, key, Kept{pool = p.name, handle = strings.clone(o.handle), until = o.until, at = time.now()})
			}
			continue
		}
		log.infof("kept vm %s (pool %s): %s; destroying", key, o.pool, reason)
		if !destroy_vm(d, o.provider, o.node, o.id, o.status == "running") {
			in_use[o.pool] += 1 // it is still there: the next tick tries again
			continue
		}
		key_put(&d.kept_gone, key, time.now())
		d.view.destroyed[key] = true
		sync.guard(&d.mu)
		kept_drop(d, key)
	}
}

// forget_kept forgets kept machines that are gone, such as one that someone removed by hand, also if
// another machine has its id now. machines are the kept ones that were listed, which may be from just
// before a machine was noted.
forget_kept :: proc(d: ^Daemon, machines: []Owned_Vm) {
	listed := make(map[string]bool, len(machines), context.temp_allocator)
	for o in machines {
		listed[owned_key(d, o)] = true
	}
	gone := make([dynamic]string, 0, 2, context.temp_allocator)
	for key, at in d.kept_gone {
		if time.since(at) >= KEPT_GONE_HOLD {
			append(&gone, key)
		}
	}
	for key in gone {
		key_drop(&d.kept_gone, key)
	}
	clear(&gone)
	sync.guard(&d.mu)
	for key, k in d.kept {
		if key not_in listed && time.since(k.at) > time.Minute {
			append(&gone, key)
		}
	}
	for key in gone {
		kept_drop(d, key)
	}
}
