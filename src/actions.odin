package orcjo

// What an administrator does in the web interface beyond the configuration: pause a pool, and
// remove a machine. The web thread only writes down what is wanted, in Shared_Snapshot; the main
// loop, which is the only one to remove machines, acts on it in its next tick.

import "core:log"
import "core:strings"
import "core:sync"
import "core:time"

// Pause: a paused pool gets no jobs and keeps no warm machines; running jobs go on. Pauses are in
// the web interface's database, so they outlive a restart. They are no configuration: that says
// what a pool is, not whether it is in use today.
Pause :: struct {
	user: string, // heap
	at:   i64,
}

// Removal: a machine to remove. An id may belong to another machine by the time the main loop
// looks (Proxmox uses them again), so it also says whose machine was meant.
Removal :: struct {
	handle: string, // the job's, or "" for a warm machine (heap)
	user:   string, // heap
	at:     time.Time,
}

// pauses_load reads the pauses at the start and forgets those of pools that are gone.
pauses_load :: proc(db: Db, s: ^Shared_Snapshot, pools: []Pool) -> (err: string) {
	rows: Db_Rows
	gone := make([dynamic]string, 0, 2, context.temp_allocator)
	{
		if rows, err = db_query(db, "SELECT pool, user, at FROM paused_pools"); err != "" {
			return
		}
		defer db_done(&rows)
		sync.guard(&s.mu)
		for {
			found: bool
			if found, err = db_next(&rows); err != "" {
				return
			}
			if !found {
				break
			}
			pool := db_col_text(rows, 0)
			if _, known := pool_by_name(pools, pool); !known {
				append(&gone, pool)
				continue
			}
			p := Pause{user = strings.clone(db_col_text(rows, 1)), at = db_col_int(rows, 2)}
			key_put(&s.paused, pool, p)
			log.warnf("pool %s is paused, by %q in the web interface: it gets no jobs", pool, p.user)
		}
	}
	for pool in gone {
		if _, err = db_run(db, "DELETE FROM paused_pools WHERE pool = ?", pool); err != "" {
			return
		}
	}
	return
}

// pause_set pauses a pool or lets it go on. Web thread only.
pause_set :: proc(db: Db, s: ^Shared_Snapshot, pool, user: string, paused: bool, now: i64) -> (err: string) {
	if paused {
		_, err = db_run(db, "INSERT INTO paused_pools (pool, user, at) VALUES (?, ?, ?) ON CONFLICT (pool) DO NOTHING", pool, user, now)
	} else {
		_, err = db_run(db, "DELETE FROM paused_pools WHERE pool = ?", pool)
	}
	if err != "" {
		return
	}
	sync.guard(&s.mu)
	old, was := s.paused[pool]
	switch {
	case paused && !was:
		key_put(&s.paused, pool, Pause{user = strings.clone(user), at = now})
	case !paused && was:
		key_drop(&s.paused, pool)
		delete(old.user)
	}
	return
}

// paused_now copies the names of the paused pools for one tick.
paused_now :: proc(d: ^Daemon) -> map[string]bool {
	if d.shared == nil {
		return nil
	}
	sync.guard(&d.shared.mu)
	out := make(map[string]bool, len(d.shared.paused), context.temp_allocator)
	for pool in d.shared.paused {
		out[strings.clone(pool, context.temp_allocator)] = true
	}
	return out
}

// removal_ask notes that a machine is to be removed. Web thread only.
removal_ask :: proc(s: ^Shared_Snapshot, key, handle, user: string) {
	sync.guard(&s.mu)
	removal_drop(s, key)
	key_put(&s.removals, key, Removal{handle = strings.clone(handle), user = strings.clone(user), at = time.now()})
}

// removal_of returns who wants the machine removed, if anyone. Main thread only.
removal_of :: proc(d: ^Daemon, o: Owned_Vm) -> (user: string, wanted: bool) {
	if d.shared == nil {
		return
	}
	sync.guard(&d.shared.mu)
	r := d.shared.removals[owned_key(d, o)] or_return
	if r.handle != o.handle {
		return
	}
	return strings.clone(r.user, context.temp_allocator), true
}

// removals_settle forgets the removals that are done: the machine was removed, or it was not there
// any more. If its provider did not answer, or the machine is still there (its last words are being
// read, or it can't be destroyed), the removal stays for a later tick. The caller holds s.mu.
removals_settle :: proc(d: ^Daemon, s: ^Shared_Snapshot, v: ^Tick_View) {
	done := make([dynamic]string, 0, 4, context.temp_allocator)
	for key, r in s.removals {
		provider, _, _ := strings.partition(key, "/")
		for pr, i in d.cfg.providers {
			if pr.name == provider && v.providers[i].ok && time.diff(r.at, v.start) > 0 && !still_there(d, v, i, key, r.handle) {
				append(&done, key)
			}
		}
	}
	for key in done {
		removal_drop(s, key)
	}
}

// still_there: whether this tick listed the machine that a removal means, and did not destroy it.
@(private = "file")
still_there :: proc(d: ^Daemon, v: ^Tick_View, provider: int, key, handle: string) -> bool {
	if key in v.destroyed {
		return false
	}
	for m in v.providers[provider].machines {
		if machine_key(d, provider, m.id) == key {
			o, ok := parse_owned(m, provider)
			return ok && o.handle == handle
		}
	}
	return false
}

@(private = "file")
removal_drop :: proc(s: ^Shared_Snapshot, key: string) {
	if r, found := s.removals[key]; found {
		key_drop(&s.removals, key)
		delete(r.handle)
		delete(r.user)
	}
}
