package orcjo

// The history of jobs, for the web interface: when OrcJo first saw each job, when it launched a
// machine for it, when the machine went, and how the job ended. Nothing here decides anything.
// OrcJo finds its running jobs by their machines' tags; without this database it would do the same.
//
// Launch threads and the main loop record() events in memory. At the end of each tick the main
// loop writes them to the database, and asks Forgejo how the jobs that ended went. The web thread
// reads the same database through a connection of its own.

import "core:log"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:time"

RESULTS_PER_TICK :: 5 // jobs whose result is asked of Forgejo in one tick, at most
RESULT_RETRY :: 60 // seconds before a job that Forgejo does not call over yet is asked about again
RESULT_GIVE_UP :: 24 * 3600 // seconds after its end that a job's result is no longer asked for
LOST_AFTER :: 60 // seconds a job may be without a machine, a launch or a place in the waiting list
PRUNE_EVERY :: 3600 // seconds

History :: struct {
	mu:        sync.Mutex, // guards batch and metrics
	batch:     ^Event_Batch,
	metrics:   Metrics,
	// Main thread only:
	db:        Db,
	keep_days: int,
	pruned_at: i64,
	failing:   bool, // the last write failed
}

UNSAVED_MAX :: 16 << 20 // bytes of events kept while the database can't be written

// Event_Batch: the events that are not in the database yet, normally those since the last tick. All
// their memory is in the arena.
Event_Batch :: struct {
	arena:  virtual.Arena,
	events: [dynamic]Event,
}

Event :: struct {
	at:   i64, // unix time
	what: Event_Kind,
}

Event_Kind :: union {
	Launch_Started,
	Delivered,
	Launch_Failed,
	Ended,
	Repo_Named,
	Orphan_Deleted,
	Build_Started,
	Build_Output,
	Build_Ended,
	Machine_Log,
}

Launch_Started :: struct {
	job:            Fj_Job,
	seen:           time.Time, // when it was first in the waiting list ({} if unknown)
	pool, provider: string,
	warm:           bool,
}

Delivered :: struct {
	handle, pool, machine, node: string,
	warm:                        bool,
	took:                        time.Duration,
}

Launch_Failed :: struct {
	handle: string, // "" for a warm machine
	pool:   string,
	stage:  Launch_Stage,
	err:    string,
}

// Ended: a job's machine was removed.
Ended :: struct {
	vm:       Owned_Vm,
	provider: string, // set by record
	kind:     End_Kind,
	reason:   string,
}

Repo_Named :: struct {
	id:   i64,
	name: string,
}

Orphan_Deleted :: struct {}

history_open :: proc(cfg: Config) -> (h: ^History, err: string) {
	db: Db
	if db, err = db_open(join_path(cfg.web.data_dir, "orcjo.db")); err != "" {
		return
	}
	// A power cut may lose the last few rows, but never damages the file.
	if err = db_exec(db, "PRAGMA synchronous = NORMAL"); err != "" {
		db_close(&db)
		return
	}
	// A build that was running when OrcJo stopped has no end.
	if _, err = db_run(db, "UPDATE builds SET ended = ?, result = 'failed', error = 'OrcJo stopped while it ran' WHERE ended = 0", time.time_to_unix(time.now())); err != "" {
		db_close(&db)
		return
	}
	h = new(History)
	h.db = db
	h.keep_days = cfg.web.history_days
	h.metrics = metrics_make(cfg.pools)
	h.batch = new(Event_Batch)
	return h, ""
}

history_close :: proc(h: ^History) {
	db_close(&h.db)
	batch_free(h.batch)
	metrics_delete(&h.metrics)
	free(h)
}

@(private = "file")
batch_free :: proc(b: ^Event_Batch) {
	virtual.arena_destroy(&b.arena)
	free(b)
}

// record notes an event, copying what it needs. Any thread.
record :: proc(d: ^Daemon, what: Event_Kind) {
	h := d.history
	if h == nil {
		return
	}
	now := time.now()
	sync.guard(&h.mu)
	metrics_count(&h.metrics, what, now)
	if _, only_counted := what.(Orphan_Deleted); only_counted {
		return
	}
	what := what
	if e, ok := &what.(Ended); ok {
		e.provider = d.cfg.providers[e.vm.provider].name
	}
	batch_add(h.batch, Event{at = time.time_to_unix(now), what = what})
}

// batch_add adds an event to a batch, copying what it needs.
@(private = "file")
batch_add :: proc(b: ^Event_Batch, e: Event) {
	a := virtual.arena_allocator(&b.arena)
	copied: Event_Kind
	switch v in e.what {
	case Launch_Started:
		c := v
		c.job = Fj_Job{id = v.job.id, repo_id = v.job.repo_id, handle = strings.to_lower(v.job.handle, a), name = strings.clone(v.job.name, a), html_url = strings.clone(v.job.html_url, a)}
		c.job.runs_on = make([]string, 1, a)
		c.job.runs_on[0] = strings.join(v.job.runs_on, " ", a) // as the database has them
		copied = c // pool and provider are the config's
	case Delivered:
		c := v
		c.handle = strings.clone(v.handle, a)
		c.machine = strings.clone(v.machine, a)
		c.node = strings.clone(v.node, a) // the launch's, which frees it
		copied = c
	case Launch_Failed:
		c := v
		c.handle = strings.clone(v.handle, a)
		c.err = strings.clone(v.err, a)
		copied = c
	case Ended:
		c := v
		c.vm.id = strings.clone(v.vm.id, a)
		c.vm.node = strings.clone(v.vm.node, a)
		c.vm.pool = strings.clone(v.vm.pool, a)
		c.vm.handle = strings.clone(v.vm.handle, a)
		c.reason = strings.clone(v.reason, a)
		copied = c
	case Repo_Named:
		copied = Repo_Named{id = v.id, name = strings.clone(v.name, a)}
	case Orphan_Deleted:
		copied = v
	case Build_Started:
		copied = Build_Started{strings.clone(v.handle, a), v.definition, v.provider, v.node, strings.clone(v.why, a)} // the others are the config's
	case Build_Output:
		copied = Build_Output{strings.clone(v.handle, a), strings.clone(v.text, a)}
	case Build_Ended:
		copied = Build_Ended{strings.clone(v.handle, a), strings.clone(v.template, a), v.result, strings.clone(v.err, a)}
	case Machine_Log:
		copied = Machine_Log{strings.clone(v.handle, a), v.pool, strings.clone(v.machine, a), strings.clone(v.node, a), strings.clone(v.why, a), strings.clone(v.text, a), strings.clone(v.err, a), v.kept} // the pool is the config's
	}
	if b.events == nil {
		b.events = make([dynamic]Event, 0, 16, a)
	}
	append(&b.events, Event{at = e.at, what = copied})
}

// note_waiting remembers when each waiting job was first listed. Main thread only.
note_waiting :: proc(d: ^Daemon, v: ^Tick_View) {
	for sj in v.scope_jobs {
		if !sj.ok {
			return // a job that is missing may still be waiting
		}
	}
	now := time.now()
	d.forgejo_ok_at = now
	v.jobs_known = true
	if d.history == nil && d.notifier == nil {
		return
	}
	waiting := make(map[string]bool, len(v.jobs), context.temp_allocator)
	for j in v.jobs {
		waiting[j.key] = true
		if j.key not_in d.first_seen {
			key_put(&d.first_seen, j.key, now)
		}
	}
	forget_gone(&d.first_seen, waiting)
}

// history_tick brings the database up to date at the end of a tick. Main thread only.
history_tick :: proc(d: ^Daemon, v: ^Tick_View) {
	h := d.history
	if h == nil {
		return
	}
	now := time.time_to_unix(time.now())
	err := write_events(h)
	if err == "" && v.all_listed && v.jobs_known {
		err = close_lost_jobs(d, v, now)
	}
	if err == "" && v.jobs_known {
		err = learn_results(d, now)
	}
	if err == "" && now - h.pruned_at >= PRUNE_EVERY {
		h.pruned_at = now
		err = history_prune(h.db, now - i64(h.keep_days) * 86400)
	}
	// Once, not every tick: a full disk stays full for a while.
	if err != "" && !h.failing {
		log.errorf("history: %s; OrcJo keeps what happened and tries again", err)
	} else if err == "" && h.failing {
		log.infof("history: the database can be written again")
	}
	h.failing = err != ""
}

// write_events empties the batch into the database. If that fails, the events stay in the batch for
// the next time: without the end of a build, say, its row would stay open. Main thread only.
write_events :: proc(h: ^History) -> (err: string) {
	batch := h.batch
	{
		sync.guard(&h.mu)
		if len(batch.events) == 0 {
			return
		}
		h.batch = new(Event_Batch)
	}
	if err = write_batch(h.db, batch.events[:]); err == "" {
		batch_free(batch)
		return
	}
	if virtual.arena_total_used(&batch.arena) > UNSAVED_MAX {
		log.errorf("history: %d events could not be written for too long; the history will lack them", len(batch.events))
		batch_free(batch)
		return
	}
	// What came in since goes after them.
	sync.guard(&h.mu)
	for e in h.batch.events {
		batch_add(batch, e)
	}
	batch_free(h.batch)
	h.batch = batch
	return
}

// write_batch writes all events or none.
@(private = "file")
write_batch :: proc(db: Db, events: []Event) -> (err: string) {
	if err = db_exec(db, "BEGIN IMMEDIATE"); err != "" {
		return
	}
	for e in events {
		if err = write_event(db, e); err != "" {
			db_exec(db, "ROLLBACK")
			return
		}
	}
	if err = db_exec(db, "COMMIT"); err != "" {
		db_exec(db, "ROLLBACK") // or the next BEGIN would fail
	}
	return
}

write_event :: proc(db: Db, e: Event) -> (err: string) {
	switch v in e.what {
	case Launch_Started:
		// A job comes by again when its last launch failed or no runner took it.
		seen := time.time_to_unix(v.seen) if v.seen != {} else e.at
		_, err = db_run(
			db,
			`INSERT INTO jobs (handle, job_id, repo_id, name, url, labels, pool, provider, warm, seen, launched, launches)
			VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 1)
			ON CONFLICT (handle) DO UPDATE SET
				pool = excluded.pool, provider = excluded.provider, warm = excluded.warm, launched = excluded.launched,
				launches = launches + 1, machine = '', node = '', delivered = 0, ended = 0, end_reason = '',
				result = '', started = 0, stopped = 0, checked = 0`,
			v.job.handle, v.job.id, v.job.repo_id, v.job.name, v.job.html_url, v.job.runs_on[0], v.pool, v.provider, i64(v.warm), seen, e.at,
		)
	case Delivered:
		_, err = db_run(db, "UPDATE jobs SET delivered = ?, machine = ?, node = ? WHERE handle = ?", e.at, v.machine, v.node, v.handle)
	case Launch_Failed:
		_, err = db_run(db, "INSERT INTO failures (at, handle, pool, stage, error) VALUES (?, ?, ?, ?, ?)", e.at, v.handle, v.pool, launch_stage_names[v.stage], v.err)
	case Ended:
		// Without a row, the job is from before there was a history: its tags tell the most.
		since := v.vm.assigned if v.vm.assigned != 0 else e.at - v.vm.uptime
		_, err = db_run(
			db,
			`INSERT INTO jobs (handle, job_id, repo_id, pool, provider, machine, node, warm, seen, launched, delivered, ended, end_reason)
			VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?9, ?9, ?10, ?11)
			ON CONFLICT (handle) DO UPDATE SET
				machine = excluded.machine, node = excluded.node, ended = excluded.ended, end_reason = excluded.end_reason`,
			v.vm.handle, v.vm.job_id, v.vm.repo_id, v.vm.pool, v.provider, v.vm.id, v.vm.node, i64(v.vm.assigned != 0), since, e.at, v.reason,
		)
	case Repo_Named:
		_, err = db_run(db, "INSERT INTO repos (id, name) VALUES (?, ?) ON CONFLICT (id) DO UPDATE SET name = excluded.name", v.id, v.name)
	case Orphan_Deleted:
	case Build_Started:
		_, err = db_run(db, "INSERT INTO builds (handle, definition, provider, node, why, started) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT (handle) DO NOTHING", v.handle, v.definition, v.provider, v.node, v.why, e.at)
	case Build_Output:
		_, err = db_run(db, "UPDATE builds SET log = log || ? WHERE handle = ?", v.text, v.handle)
	case Build_Ended:
		_, err = db_run(db, "UPDATE builds SET ended = ?, result = ?, template = ?, error = ? WHERE handle = ?", e.at, build_result_names[v.result], v.template, v.err, v.handle)
	case Machine_Log:
		if _, err = db_run(db, "INSERT INTO machine_logs (at, handle, pool, machine, node, why, log, error, kept) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)", e.at, v.handle, v.pool, v.machine, v.node, v.why, v.text, v.err, v.kept); err != "" {
			return
		}
		// A job that fails again and again must not fill the disk.
		_, err = db_run(db, "DELETE FROM machine_logs WHERE handle = ?1 AND id NOT IN (SELECT id FROM machine_logs WHERE handle = ?1 ORDER BY id DESC LIMIT ?2)", v.handle, i64(MACHINE_LOGS_PER_JOB))
	}
	return
}

// close_lost_jobs ends the rows of jobs that OrcJo no longer has anything to do with: their
// machine went while OrcJo was not running, or the job was cancelled after a failed launch.
@(private = "file")
close_lost_jobs :: proc(d: ^Daemon, v: ^Tick_View, now: i64) -> (err: string) {
	Lost :: struct {
		id:        i64,
		delivered: bool,
	}
	lost := make([dynamic]Lost, 0, 4, context.temp_allocator)
	{
		rows: Db_Rows
		if rows, err = db_query(
			d.history.db,
			`SELECT id, handle, delivered FROM jobs j WHERE ended = 0 AND launched < ?1 AND delivered < ?1
			AND NOT EXISTS (SELECT 1 FROM failures f WHERE f.handle = j.handle AND f.at >= ?1)`,
			now - LOST_AFTER,
		); err != "" {
			return
		}
		defer db_done(&rows)
		for {
			found: bool
			if found, err = db_next(&rows); err != "" {
				return
			}
			if !found {
				break
			}
			handle := db_col_text(rows, 1)
			sync.mutex_lock(&d.mu)
			launching := handle in d.launching
			sync.mutex_unlock(&d.mu)
			if launching || has_machine(d, v, handle) || handle in d.first_seen {
				continue
			}
			append(&lost, Lost{id = db_col_int(rows, 0), delivered = db_col_int(rows, 2) != 0})
		}
	}
	for l in lost {
		reason := "its machine was already gone when OrcJo looked" if l.delivered else "the job was over before OrcJo had a machine for it"
		if _, err = db_run(d.history.db, "UPDATE jobs SET ended = ?, end_reason = ? WHERE id = ?", now, reason, l.id); err != "" {
			return
		}
	}
	return
}

// learn_results asks Forgejo how jobs went whose machine is gone. Usually that is known by then;
// if not (a job cut off in the middle) it is asked again for a while.
@(private = "file")
learn_results :: proc(d: ^Daemon, now: i64) -> (err: string) {
	db := d.history.db
	Asked :: struct {
		id, job_id, repo_id: i64,
		pool:                string,
	}
	list := make([dynamic]Asked, 0, RESULTS_PER_TICK, context.temp_allocator)
	{
		rows: Db_Rows
		if rows, err = db_query(
			db,
			`SELECT id, job_id, repo_id, pool FROM jobs
			WHERE ended > ? AND result = '' AND job_id <> 0 AND repo_id <> 0 AND checked <= ?
			ORDER BY checked, ended LIMIT ?`,
			now - RESULT_GIVE_UP, now - RESULT_RETRY, i64(RESULTS_PER_TICK),
		); err != "" {
			return
		}
		defer db_done(&rows)
		for {
			found: bool
			if found, err = db_next(&rows); err != "" {
				return
			}
			if !found {
				break
			}
			append(&list, Asked{id = db_col_int(rows, 0), job_id = db_col_int(rows, 1), repo_id = db_col_int(rows, 2), pool = db_col_text(rows, 3)})
		}
	}
	for a in list {
		job: Fj_Job
		repo, ferr := repo_name(d, a.repo_id)
		if ferr == "" {
			job, ferr = fj_job(d.fj, repo, a.job_id)
		}
		if ferr == "" && job_over(job.status) {
			started, stopped := job_times(job)
			if _, err = db_run(
				db,
				"UPDATE jobs SET result = ?, started = ?, stopped = ?, name = ?, url = ?, labels = ? WHERE id = ?",
				job.status, started, stopped, job.name, job.html_url, strings.join(job.runs_on, " ", context.temp_allocator), a.id,
			); err != "" {
				return
			}
			sync.guard(&d.history.mu)
			metrics_result(&d.history.metrics, a.pool, job.status)
			continue
		}
		if _, err = db_run(db, "UPDATE jobs SET checked = ? WHERE id = ?", now, a.id); err != "" {
			return
		}
		if ferr != "" {
			log.debugf("history: job %d: %s", a.job_id, ferr)
			// Perhaps the repository has a new name: look it up again next time.
			if name, cached := d.repo_names[a.repo_id]; cached {
				delete_key(&d.repo_names, a.repo_id)
				delete(name)
			}
			return // Forgejo may be slow to fail: no more this tick
		}
	}
	return
}

history_prune :: proc(db: Db, before: i64) -> (err: string) {
	if _, err = db_run(db, "DELETE FROM jobs WHERE ended > 0 AND ended < ?", before); err != "" {
		return
	}
	if _, err = db_run(db, "DELETE FROM failures WHERE at < ?", before); err != "" {
		return
	}
	if _, err = db_run(db, "DELETE FROM machine_logs WHERE at < ?", before); err != "" {
		return
	}
	if _, err = db_run(db, "DELETE FROM repos WHERE id NOT IN (SELECT repo_id FROM jobs)"); err != "" {
		return
	}
	_, err = db_run(db, "DELETE FROM builds WHERE ended > 0 AND ended < ?", before)
	return
}
