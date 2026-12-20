package orcjo

// The pages about the past: Jobs, one job, and Statistics. They read the history database
// (history.odin) over the web thread's own connection.

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"

JOBS_PER_PAGE :: 50

// ---- times ----

// Zone is a browser's time zone. It keeps the last one loaded: most requests have the same.
Zone :: struct {
	name:   string, // heap
	region: ^datetime.TZ_Region, // nil for UTC, or when this machine doesn't know the zone
}

// zone_use makes z the zone with this name, such as "Europe/Berlin".
zone_use :: proc(z: ^Zone, name: string) {
	if name == z.name {
		return
	}
	timezone.region_destroy(z.region)
	delete(z.name)
	z^ = Zone{name = strings.clone(name)}
	// The name is part of a file's path.
	if len(name) == 0 || len(name) > 64 || name[0] == '/' {
		return
	}
	for c in transmute([]u8)name {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '+', '-', '/':
		case:
			return
		}
	}
	z.region, _ = timezone.region_load(name)
}

// local turns a unix time into what its date and time would be as a unix time in the zone.
local :: proc(z: Zone, at: i64) -> i64 {
	if z.region == nil {
		return at
	}
	utc, _ := time.time_to_datetime(time.unix(at, 0))
	there, ok := timezone.datetime_to_tz(utc, z.region)
	if !ok {
		return at
	}
	t, _ := time.datetime_to_time(there)
	return time.time_to_unix(t)
}

@(private = "file", rodata)
months := [13]string{"", "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"}

@(private = "file")
day_text :: proc(local_at: i64) -> string {
	_, month, day := time.date(time.unix(local_at, 0))
	return fmt.tprintf("%d %s", day, months[int(month)])
}

@(private = "file")
clock_text :: proc(local_at: i64, seconds := false) -> string {
	h, m, s := time.clock(time.unix(local_at, 0))
	return fmt.tprintf("%02d:%02d:%02d", h, m, s) if seconds else fmt.tprintf("%02d:%02d", h, m)
}

when_text :: proc(z: Zone, at: i64, seconds := false) -> string {
	l := local(z, at)
	return fmt.tprintf("%s, %s", day_text(l), clock_text(l, seconds))
}

zone_note :: proc(b: ^strings.Builder, z: Zone) {
	html(b, `<p class="foot">Times are in {}.</p>`, z.name if z.region != nil else "UTC")
}

// exact_duration is short_duration with the seconds left in up to an hour.
exact_duration :: proc(seconds: i64) -> string {
	s := max(seconds, 0)
	if s < 60 || s >= 3600 {
		return short_duration(s)
	}
	return fmt.tprintf("%d min %d s", s / 60, s % 60)
}

// between is the time from a to b, or "" if either is not known.
@(private = "file")
between :: proc(a, b: i64) -> string {
	return exact_duration(b - a) if a != 0 && b != 0 else ""
}

// ---- jobs ----

Job_Row :: struct {
	id, job_id:                                                         i64,
	handle, name, url, labels, repo, pool, provider, machine, node:     string,
	warm:                                                               bool,
	launches, seen, launched, delivered, ended, started, stopped:       i64,
	end_reason, result:                                                 string,
	failures, failed_at:                                                i64, // its failed launches, and the last one's time
}

@(private = "file")
JOB_SELECT :: `SELECT j.id, j.job_id, j.handle, j.name, j.url, j.labels, coalesce(r.name, ''), j.pool, j.provider,
	j.machine, j.node, j.warm, j.launches, j.seen, j.launched, j.delivered, j.ended, j.started, j.stopped,
	j.end_reason, j.result,
	(SELECT count(*) FROM failures f WHERE f.handle = j.handle),
	(SELECT coalesce(max(f.at), 0) FROM failures f WHERE f.handle = j.handle)
	FROM jobs j LEFT JOIN repos r ON r.id = j.repo_id `

@(private = "file")
job_row :: proc(r: Db_Rows) -> Job_Row {
	return Job_Row {
		id = db_col_int(r, 0), job_id = db_col_int(r, 1), handle = db_col_text(r, 2), name = db_col_text(r, 3), url = db_col_text(r, 4),
		labels = db_col_text(r, 5), repo = db_col_text(r, 6), pool = db_col_text(r, 7), provider = db_col_text(r, 8),
		machine = db_col_text(r, 9), node = db_col_text(r, 10), warm = db_col_int(r, 11) != 0, launches = db_col_int(r, 12),
		seen = db_col_int(r, 13), launched = db_col_int(r, 14), delivered = db_col_int(r, 15), ended = db_col_int(r, 16),
		started = db_col_int(r, 17), stopped = db_col_int(r, 18), end_reason = db_col_text(r, 19), result = db_col_text(r, 20),
		failures = db_col_int(r, 21), failed_at = db_col_int(r, 22),
	}
}

@(private = "file")
job_title :: proc(j: Job_Row) -> string {
	return j.name if j.name != "" else fmt.tprintf("Job %d", j.job_id)
}

@(private = "file")
job_badge :: proc(j: Job_Row) -> Raw {
	switch {
	case j.ended == 0 && j.delivered != 0:
		return badge(.Neutral, "Running")
	case j.ended == 0 && j.failed_at >= j.launched:
		return badge(.Warning, "Launch failed, trying again")
	case j.ended == 0:
		return badge(.Neutral, "Starting")
	}
	switch j.result {
	case "success": return badge(.Good, "Succeeded")
	case "failure": return badge(.Critical, "Failed")
	case "cancelled": return badge(.Neutral, "Cancelled")
	case "skipped": return badge(.Neutral, "Skipped")
	}
	return badge(.Neutral, "Ended, result not known")
}

Job_Filter :: struct {
	result, pool, repo: string, // "" for all
	page:               int, // from 0
}

@(private = "file")
Result_Filter :: struct {
	name, title: string,
	where_:      string,
}

@(private = "file", rodata)
result_filters := [?]Result_Filter {
	{"", "All jobs", ""},
	{"open", "Not ended yet", "j.ended = 0"},
	{"success", "Succeeded", "j.result = 'success'"},
	{"failure", "Failed", "j.result = 'failure'"},
	{"cancelled", "Cancelled", "j.result = 'cancelled'"},
	{"trouble", "Had a failed launch", "EXISTS (SELECT 1 FROM failures f WHERE f.handle = j.handle)"},
}

@(private = "file")
jobs_path :: proc(f: Job_Filter, page: int) -> string {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "/jobs")
	sep := "?"
	for kv in ([?][2]string{{"result", f.result}, {"pool", f.pool}, {"repo", f.repo}, {"page", fmt.tprint(page) if page > 0 else ""}}) {
		if kv[1] != "" {
			fmt.sbprintf(&b, "%s%s=%s", sep, kv[0], url_escape_string(kv[1]))
			sep = "&"
		}
	}
	return strings.to_string(b)
}

// db_texts returns the first column of each row.
@(private = "file")
db_texts :: proc(db: Db, sql: cstring) -> (list: []string, err: string) {
	out := make([dynamic]string, 0, 8, context.temp_allocator)
	rows: Db_Rows
	if rows, err = db_query(db, sql); err != "" {
		return
	}
	defer db_done(&rows)
	for {
		found: bool
		if found, err = db_next(&rows); err != "" || !found {
			return out[:], err
		}
		append(&out, db_col_text(rows, 0))
	}
}

// jobs_view is the Jobs page: the latest launch first.
jobs_view :: proc(db: Db, filter: Job_Filter, z: Zone, now: i64) -> (page: Page, err: string) {
	f := filter
	wheres := make([dynamic]string, 0, 4, context.temp_allocator)
	args := make([dynamic]Db_Value, 0, 4, context.temp_allocator)
	result := result_filters[0]
	for r in result_filters {
		if r.name == f.result {
			result = r
		}
	}
	f.result = result.name // forget one that doesn't exist
	if result.where_ != "" {
		append(&wheres, result.where_)
	}
	if f.pool != "" {
		append(&wheres, "j.pool = ?")
		append(&args, f.pool)
	}
	if f.repo != "" {
		append(&wheres, "r.name = ?")
		append(&args, f.repo)
	}
	where_ := ""
	if len(wheres) > 0 {
		where_ = strings.concatenate({"WHERE ", strings.join(wheres[:], " AND ", context.temp_allocator)}, context.temp_allocator)
	}

	jobs := make([dynamic]Job_Row, 0, JOBS_PER_PAGE + 1, context.temp_allocator)
	{
		append(&args, i64(JOBS_PER_PAGE + 1), i64(f.page * JOBS_PER_PAGE)) // one more tells whether there is a next page
		rows: Db_Rows
		if rows, err = db_query(db, fmt.ctprintf("%s %s ORDER BY j.launched DESC, j.id DESC LIMIT ? OFFSET ?", JOB_SELECT, where_), ..args[:]); err != "" {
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
			append(&jobs, job_row(rows))
		}
	}
	more := len(jobs) > JOBS_PER_PAGE
	if more {
		pop(&jobs)
	}

	fixed := page_builder()
	html(&fixed, `<form class="filters" method="get" action="/jobs">`)
	options :: proc(b: ^strings.Builder, name, title, all, chosen: string, list: []string) {
		html(b, `<label>{}<select name="{}"><option value="">{}</option>`, title, name, all)
		listed := chosen == ""
		for o in list {
			html(b, `<option{}>{}</option>`, Raw(" selected") if o == chosen else Raw(""), o)
			listed |= o == chosen
		}
		if !listed {
			html(b, `<option selected>{}</option>`, chosen)
		}
		html(b, `</select></label>`)
	}
	html(&fixed, `<label>Show<select name="result">`)
	for r in result_filters {
		html(&fixed, `<option value="{}"{}>{}</option>`, r.name, Raw(" selected") if r.name == f.result else Raw(""), r.title)
	}
	html(&fixed, `</select></label>`)
	pools, repos: []string
	if pools, err = db_texts(db, "SELECT DISTINCT pool FROM jobs ORDER BY pool"); err != "" {
		return
	}
	if repos, err = db_texts(db, "SELECT name FROM repos ORDER BY name COLLATE NOCASE"); err != "" {
		return
	}
	options(&fixed, "pool", "Pool", "All pools", f.pool, pools)
	options(&fixed, "repo", "Repository", "All repositories", f.repo, repos)
	html(&fixed, `<button>Apply</button></form>`)

	b := page_builder()
	html(&b, `<section class="card">`)
	if len(jobs) == 0 {
		if f == {} {
			html(&b, `<p class="empty">No jobs yet. They show up here when OrcJo launches a machine for them.</p>`)
		} else {
			html(&b, `<p class="empty">No jobs match. <a href="/jobs">Show all jobs</a></p>`)
		}
	} else {
		html(&b, `<div class="scroll"><table>
<thead><tr><th>Job</th><th>Result</th><th>Pool</th><th>Launched</th><th>Waited</th><th>Launch took</th><th>Ran for</th></tr></thead><tbody>`)
		for j in jobs {
			ran := between(j.started, j.stopped)
			if j.ended == 0 {
				ran = between(j.delivered, now)
			}
			html(
				&b,
				`<tr><td><a href="/jobs/{}">{}</a><br><small>{}</small></td><td>{}</td><td>{}{}</td><td class="time">{}</td><td class="time">{}</td><td class="time">{}</td><td class="time">{}</td></tr>`,
				j.id, job_title(j), j.repo, job_badge(j), j.pool, Raw("<br><small>warm machine</small>") if j.warm else Raw(""), when_text(z, j.launched), between(j.seen, j.launched), between(j.launched, j.delivered), ran,
			)
		}
		html(&b, `</tbody></table></div>`)
	}
	if f.page > 0 || more {
		html(&b, `<p class="pages">`)
		if f.page > 0 {
			html(&b, `<a href="{}">Newer jobs</a>`, jobs_path(f, f.page - 1))
		}
		if more {
			html(&b, `<a href="{}">Older jobs</a>`, jobs_path(f, f.page + 1))
		}
		html(&b, `</p>`)
	}
	html(&b, `</section>`)
	zone_note(&b, z)
	return Page{menu = .Jobs, title = "Jobs", path = jobs_path(f, f.page), fixed = strings.to_string(fixed), live = strings.to_string(b)}, ""
}

// job_view is the page of one job: what is known about it and what happened when.
job_view :: proc(db: Db, id: i64, z: Zone, now: i64) -> (page: Page, found: bool, err: string) {
	j: Job_Row
	{
		rows: Db_Rows
		if rows, err = db_query(db, JOB_SELECT + "WHERE j.id = ?", id); err != "" {
			return
		}
		defer db_done(&rows)
		if found, err = db_next(&rows); err != "" || !found {
			return
		}
		j = job_row(rows)
	}

	Step :: struct {
		at:         i64,
		what, more: string,
		bad:        bool,
	}
	steps := make([dynamic]Step, 0, 8, context.temp_allocator)
	append(&steps, Step{at = j.seen, what = "OrcJo first saw the job waiting"})
	{
		rows: Db_Rows
		if rows, err = db_query(db, "SELECT at, stage, error FROM failures WHERE handle = ? ORDER BY at, id", j.handle); err != "" {
			return
		}
		defer db_done(&rows)
		for {
			more: bool
			if more, err = db_next(&rows); err != "" {
				return
			}
			if !more {
				break
			}
			append(&steps, Step{at = db_col_int(rows, 0), what = fmt.tprintf("A launch failed: %s", stage_text(db_col_text(rows, 1))), more = db_col_text(rows, 2), bad = true})
		}
	}
	append(&steps, Step{at = j.launched, what = "Launch" if j.launches <= 1 else fmt.tprintf("Launch number %d", j.launches), more = "with a warm machine" if j.warm else "with a new machine"})
	if j.delivered != 0 {
		append(&steps, Step{at = j.delivered, what = "The machine got the job", more = fmt.tprintf("after %s", exact_duration(j.delivered - j.launched))})
	}
	if j.started != 0 {
		append(&steps, Step{at = j.started, what = "The job's first step started"})
		append(&steps, Step{at = j.stopped, what = "Its last step ended", more = fmt.tprintf("after %s", exact_duration(j.stopped - j.started))})
	}
	if j.ended != 0 {
		append(&steps, Step{at = j.ended, what = "OrcJo removed the machine" if j.machine != "" else "OrcJo was done with the job", more = j.end_reason})
	}
	Last_Words :: struct {
		at:                            i64,
		machine, node, why, text, err: string,
		kept:                          i64,
	}
	words := make([dynamic]Last_Words, 0, MACHINE_LOGS_PER_JOB, context.temp_allocator)
	{
		rows: Db_Rows
		if rows, err = db_query(db, "SELECT at, machine, node, why, log, error, kept FROM machine_logs WHERE handle = ? ORDER BY id DESC", j.handle); err != "" {
			return
		}
		defer db_done(&rows)
		for {
			more: bool
			if more, err = db_next(&rows); err != "" {
				return
			}
			if !more {
				break
			}
			append(&words, Last_Words{db_col_int(rows, 0), db_col_text(rows, 1), db_col_text(rows, 2), db_col_text(rows, 3), db_col_text(rows, 4), db_col_text(rows, 5), db_col_int(rows, 6)})
		}
	}
	// Forgejo's clock and OrcJo's may differ by a second or so; what belongs first stays first.
	slice.stable_sort_by(steps[:], proc(a, b: Step) -> bool {return a.at < b.at})

	b := page_builder()
	html(&b, `<section class="card"><div class="title"><h2>{}</h2>{}</div><dl class="facts">`, job_title(j), job_badge(j))
	if strings.has_prefix(j.url, "http") {
		html(&b, `<dt>In Forgejo</dt><dd>`)
		link(&b, j.url, "Open the job and its log")
		html(&b, `</dd>`)
	}
	if j.repo != "" {
		html(&b, `<dt>Repository</dt><dd><a href="{}">{}</a></dd>`, jobs_path({repo = j.repo}, 0), j.repo)
	}
	if j.labels != "" {
		html(&b, `<dt>Runs on</dt><dd>`)
		for l in strings.split(j.labels, " ", context.temp_allocator) {
			html(&b, `<code>{}</code> `, l)
		}
		html(&b, `</dd>`)
	}
	html(&b, `<dt>Pool</dt><dd><a href="{}">{}</a></dd>`, jobs_path({pool = j.pool}, 0), j.pool)
	if j.machine != "" {
		html(&b, `<dt>Machine</dt><dd>{} on {}{}</dd>`, j.machine, j.provider, fmt.tprintf(", %s", j.node) if j.node != "" else "")
	}
	html(&b, `</dl></section><section class="card"><h2>What happened</h2><div class="scroll"><table><tbody>`)
	for s in steps {
		html(&b, `<tr><td class="time">{}</td><td>{}`, when_text(z, s.at, true), s.what)
		if s.more != "" {
			html(&b, `<br><small{}>{}</small>`, Raw(` class="error"`) if s.bad else Raw(""), s.more)
		}
		html(&b, `</td></tr>`)
	}
	html(&b, `</tbody></table></div></section>`)
	if len(words) > 0 {
		html(&b, `<section class="card"><h2>What the failed machine{} wrote</h2>`, "s" if len(words) > 1 else "")
		html(&b, `<p><small>The end of the log of OrcJo's script in the machine and of the runner. Long keys and hashes are replaced with “…”. The job may have written to it too.</small></p>`)
		for w in words {
			html(&b, `<p><b>{}{}</b>, {}<br><small class="error">{}</small></p>`, w.machine, fmt.tprintf(" on %s", w.node) if w.node != "" else "", when_text(z, w.at, true), w.why)
			if w.kept > now {
				html(&b, `<p>OrcJo keeps this machine until {} for you to look at, unless someone removes it on the <a href="/machines">Machines</a> page.</p>`, when_text(z, w.kept, true))
			}
			if w.text != "" {
				html(&b, `<pre tabindex="0" aria-label="What {} wrote">{}</pre>`, w.machine, w.text)
			}
			if w.err != "" {
				html(&b, `<p class="empty">Its log could not be read: {}.</p>`, w.err)
			}
		}
		html(&b, `</section>`)
	}
	zone_note(&b, z)
	return Page{menu = .Jobs, title = "Job", path = fmt.tprintf("/jobs/%d", id), fixed = `<p class="back"><a href="/jobs">All jobs</a></p>`, live = strings.to_string(b)}, true, ""
}

// stage_text puts a Launch_Stage's name in the history into words.
@(private = "file")
stage_text :: proc(name: string) -> string {
	for n, stage in launch_stage_names {
		if n != name {
			continue
		}
		switch stage {
		case .Runner: return "making a runner in Forgejo"
		case .Assign: return "taking a warm machine"
		case .Clone: return "making the machine"
		case .Start: return "starting the machine"
		case .Agent: return "waiting for the machine to boot"
		case .Token, .Job: return "handing over the job"
		}
	}
	return name
}

// ---- statistics ----

@(private = "file")
Range :: struct {
	name, title: string,
	step:        i64, // seconds per column
	columns:     int,
	tick_every:  int,
}

@(private = "file", rodata)
ranges := [?]Range {
	{"24h", "24 hours", 3600, 24, 6},
	{"7d", "7 days", 86400, 7, 1},
	{"30d", "30 days", 86400, 30, 7},
	{"90d", "90 days", 86400, 90, 15},
}

// Tally sums up some jobs: a pool's, a repository's or all of them.
@(private = "file")
Tally :: struct {
	jobs, good, bad, failures: int,
	busy:                      i64, // seconds that machines were there for them
	waits, cold, warm, runs:   [dynamic]i64, // seconds
	ready:                     [dynamic]i64, // from first seen to delivered
}

@(private = "file")
tally_make :: proc() -> ^Tally {
	t := new(Tally, context.temp_allocator)
	for list in ([?]^[dynamic]i64{&t.waits, &t.cold, &t.warm, &t.runs, &t.ready}) {
		list^ = make([dynamic]i64, 0, 16, context.temp_allocator)
	}
	return t
}

@(private = "file")
tally_add :: proc(t: ^Tally, j: Job_Row) {
	t.jobs += 1
	t.good += int(j.result == "success")
	t.bad += int(j.result == "failure")
	t.busy += j.ended - j.launched
	append(&t.waits, j.launched - j.seen)
	if j.delivered != 0 && j.delivered != j.launched { // the same second: a job from before the history
		append(&t.warm if j.warm else &t.cold, j.delivered - j.launched)
		append(&t.ready, j.delivered - j.seen)
	}
	if j.started != 0 {
		append(&t.runs, j.stopped - j.started)
	}
}

// percentile sorts the list and returns the value that p percent of it is at or below.
percentile :: proc(list: []i64, p: int) -> i64 {
	if len(list) == 0 {
		return 0
	}
	slice.sort(list)
	return list[max((len(list) * p + 99) / 100 - 1, 0)]
}

@(private = "file")
median_text :: proc(list: []i64) -> string {
	return exact_duration(percentile(list, 50)) if len(list) > 0 else "–"
}

@(private = "file")
success_text :: proc(t: ^Tally) -> string {
	ran := t.good + t.bad
	return fmt.tprintf("%d%%", t.good * 100 / ran) if ran > 0 else "–" // rounded down: 100% means all
}

// busiest returns, for each span of step seconds from start on, the most jobs that had a machine
// (or were getting one) at the same time. Jobs are {from, to}; to is 0 if it goes on.
busiest :: proc(jobs: [][2]i64, start, step: i64, out: []int) {
	Change :: struct {
		at: i64,
		by: int,
	}
	changes := make([dynamic]Change, 0, 2 * len(jobs), context.temp_allocator)
	for j in jobs {
		append(&changes, Change{max(j[0], start), 1})
		if j[1] != 0 {
			append(&changes, Change{max(j[1], start), -1})
		}
	}
	slice.sort_by(changes[:], proc(a, b: Change) -> bool {
		return a.by < b.by if a.at == b.at else a.at < b.at
	})
	level, next := 0, 0
	for &most, i in out {
		end := start + i64(i + 1) * step
		// What ends exactly where this span starts is not in it.
		for next < len(changes) && changes[next].at <= end - step && changes[next].by < 0 {
			level -= 1
			next += 1
		}
		most = level
		for next < len(changes) && changes[next].at < end {
			level += changes[next].by
			next += 1
			most = max(most, level)
		}
	}
}

// stats_view is the Statistics page: everything on it is about the jobs that ended in the range.
stats_view :: proc(db: Db, range_name: string, z: Zone, now: i64) -> (page: Page, err: string) {
	r := ranges[1]
	for x in ranges {
		if x.name == range_name {
			r = x
		}
	}
	// Columns are whole hours or days of the viewer's clock; the last one is the current one.
	first := local(z, now) / r.step * r.step - i64(r.columns - 1) * r.step
	since := first - (local(z, now) - now)
	// Across a change to or from summer time, now's offset is not the start's.
	since = first - (local(z, since) - since)

	all := tally_make()
	pools := make(map[string]^Tally, 8, context.temp_allocator)
	repos := make(map[string]^Tally, 16, context.temp_allocator)
	of :: proc(m: ^map[string]^Tally, key: string) -> ^Tally {
		if key not_in m {
			m[key] = tally_make()
		}
		return m[key]
	}
	results := make([][3]int, r.columns, context.temp_allocator)
	spans := make([dynamic][2]i64, 0, 64, context.temp_allocator)
	{
		rows: Db_Rows
		if rows, err = db_query(
			db,
			`SELECT j.pool, coalesce(r.name, ''), j.warm, j.seen, j.launched, j.delivered, j.ended, j.result, j.started, j.stopped
			FROM jobs j LEFT JOIN repos r ON r.id = j.repo_id WHERE j.ended = 0 OR j.ended >= ?`,
			since,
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
			j := Job_Row {
				pool = db_col_text(rows, 0), repo = db_col_text(rows, 1), warm = db_col_int(rows, 2) != 0, seen = db_col_int(rows, 3), launched = db_col_int(rows, 4),
				delivered = db_col_int(rows, 5), ended = db_col_int(rows, 6), result = db_col_text(rows, 7), started = db_col_int(rows, 8), stopped = db_col_int(rows, 9),
			}
			append(&spans, [2]i64{local(z, j.launched), local(z, j.ended) if j.ended != 0 else 0})
			if j.ended == 0 {
				continue
			}
			tally_add(all, j)
			tally_add(of(&pools, j.pool), j)
			tally_add(of(&repos, j.repo if j.repo != "" else "not known"), j)
			s := 0 if j.result == "success" else 1 if j.result == "failure" else 2
			results[clamp(int((local(z, j.ended) - first) / r.step), 0, r.columns - 1)][s] += 1
		}
	}
	Failure :: struct {
		at:                       i64,
		pool, stage, error, what: string,
		job:                      i64, // 0 if the job has no page
	}
	failures := make([dynamic]Failure, 0, 10, context.temp_allocator) // the latest
	{
		rows: Db_Rows
		if rows, err = db_query(
			db,
			`SELECT f.at, f.pool, f.stage, f.error, f.handle, coalesce(j.id, 0), coalesce(j.name, '')
			FROM failures f LEFT JOIN jobs j ON j.handle = f.handle AND f.handle <> '' WHERE f.at >= ? ORDER BY f.at DESC, f.id DESC`,
			since,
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
			all.failures += 1
			pool := db_col_text(rows, 1)
			of(&pools, pool).failures += 1
			if len(failures) < 10 {
				what := "Warm machine"
				if db_col_text(rows, 4) != "" {
					if what = db_col_text(rows, 6); what == "" {
						what = "Job"
					}
				}
				append(&failures, Failure{at = db_col_int(rows, 0), pool = pool, stage = db_col_text(rows, 2), error = db_col_text(rows, 3), job = db_col_int(rows, 5), what = what})
			}
		}
	}

	fixed := page_builder()
	html(&fixed, `<nav class="ranges" aria-label="Time range"><span>Last</span>`)
	for x in ranges {
		html(&fixed, `<a href="/stats?range={}"{}>{}</a>`, x.name, Raw(` aria-current="true"`) if x.name == r.name else Raw(""), x.title)
	}
	html(&fixed, `</nav>`)

	b := page_builder()
	html(&b, `<dl class="tiles">`)
	tile(&b, "Jobs ended", fmt.tprint(all.jobs), "")
	tile(&b, "Succeeded", success_text(all), fmt.tprintf("%d failed", all.bad) if all.good + all.bad > 0 else "")
	tile(&b, "Wait for a machine", median_text(all.ready[:]), fmt.tprintf("1 in 20 over %s", exact_duration(percentile(all.ready[:], 95))) if len(all.ready) >= 20 else "typical" if len(all.ready) > 0 else "")
	tile(&b, "Failed launches", fmt.tprint(all.failures), "")
	html(&b, `</dl>`)

	if all.jobs == 0 && len(spans) == 0 {
		html(&b, `<section class="card"><p class="empty">No jobs in this time.</p></section>`)
	} else {
		columns := make([]Chart_Column, r.columns, context.temp_allocator)
		at_once := make([]Chart_Column, r.columns, context.temp_allocator)
		most := make([]int, r.columns, context.temp_allocator)
		busiest(spans[:], first, r.step, most)
		for &c, i in columns {
			from := first + i64(i) * r.step
			if r.step == 3600 {
				c.label = fmt.tprintf("%s, %s to %s", day_text(from), clock_text(from), clock_text(from + r.step))
			} else {
				c.label = fmt.tprintf("%v, %s", time.weekday(time.unix(from, 0)), day_text(from))
			}
			if (r.columns - 1 - i) % r.tick_every == 0 {
				c.tick = clock_text(from) if r.step == 3600 else day_text(from)
			}
			c.values = results[i]
			at_once[i] = Chart_Column{label = c.label, tick = c.tick, values = {most[i], 0, 0}}
		}
		across := "Hour" if r.step == 3600 else "Day"
		render_chart(&b, Chart{title = "Jobs by result", note = fmt.tprintf("How many jobs ended each %s", "hour" if r.step == 3600 else "day"), across = across, columns = columns, series = {{"Succeeded", "succeeded"}, {"Failed", "failed"}, {"Cancelled, skipped or not known", "other"}}})
		render_chart(&b, Chart{title = "Most jobs at once", note = "Jobs that had a machine, or were getting one, at the busiest moment", across = across, columns = at_once, series = {{"Jobs at once", "at-once"}}})
	}

	if len(pools) > 0 {
		html(&b, `<section class="card"><h2>Pools</h2><p class="foot">Times are medians: half of the jobs took longer, half less.</p><div class="scroll"><table>
<thead><tr><th>Pool</th><th>Jobs</th><th>Succeeded</th><th>Failed launches</th><th>Waited for a slot</th><th>New machine ready</th><th>Warm machine ready</th><th>Ran for</th></tr></thead><tbody>`)
		names, _ := slice.map_keys(pools, context.temp_allocator)
		slice.sort(names)
		for name in names {
			t := pools[name]
			html(
				&b,
				`<tr><td><strong>{}</strong></td><td>{}</td><td>{}</td><td>{}</td><td class="time">{}</td><td class="time">{}</td><td class="time">{}</td><td class="time">{}</td></tr>`,
				name, t.jobs, success_text(t), t.failures, median_text(t.waits[:]), median_text(t.cold[:]), median_text(t.warm[:]), median_text(t.runs[:]),
			)
		}
		html(&b, `</tbody></table></div></section>`)
	}
	if len(repos) > 0 {
		Entry :: struct {
			name: string,
			t:    ^Tally,
		}
		list := make([dynamic]Entry, 0, len(repos), context.temp_allocator)
		for name, t in repos {
			append(&list, Entry{name, t})
		}
		slice.sort_by(list[:], proc(a, b: Entry) -> bool {
			return a.name < b.name if a.t.busy == b.t.busy else a.t.busy > b.t.busy
		})
		html(&b, `<section class="card"><h2>Repositories</h2><p class="foot">{}</p><div class="scroll"><table>
<thead><tr><th>Repository</th><th>Jobs</th><th>Succeeded</th><th>Machine time</th></tr></thead><tbody>`, "The ten that used the most machine time" if len(list) > 10 else "Those that used the most machine time first")
		for e in list[:min(len(list), 10)] {
			html(&b, `<tr><td>{}</td><td>{}</td><td>{}</td><td class="time">{}</td></tr>`, e.name, e.t.jobs, success_text(e.t), exact_duration(e.t.busy))
		}
		html(&b, `</tbody></table></div></section>`)
	}
	if len(failures) > 0 {
		html(&b, `<section class="card"><h2>Latest failed launches</h2><div class="scroll"><table>
<thead><tr><th>Time</th><th>Pool</th><th>For</th><th>What failed</th></tr></thead><tbody>`)
		for f in failures {
			html(&b, `<tr><td class="time">{}</td><td>{}</td><td>`, when_text(z, f.at), f.pool)
			if f.job != 0 {
				html(&b, `<a href="/jobs/{}">{}</a>`, f.job, f.what)
			} else {
				html(&b, `{}`, f.what)
			}
			html(&b, `</td><td>{}<small class="error">{}</small></td></tr>`, stage_text(f.stage), f.error)
		}
		html(&b, `</tbody></table></div></section>`)
	}
	zone_note(&b, z)
	return Page{menu = .Stats, title = "Statistics", fixed = strings.to_string(fixed), live = strings.to_string(b)}, ""
}
