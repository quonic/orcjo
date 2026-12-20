package orcjo

// The Templates pages: what OrcJo builds and when, the templates there are, and the builds with
// their logs. What runs comes from the snapshot; what has run, from the database.

import "core:fmt"
import "core:strings"
import "core:time"

// Build_Row is a build as the database has it.
Build_Row :: struct {
	id:                                      i64,
	handle, definition, provider, node, why: string,
	started, ended:                          i64, // ended is 0 while it runs
	result, template, error:                 string,
}

@(private = "file")
BUILD_SELECT :: "SELECT id, handle, definition, provider, node, why, started, ended, result, template, error FROM builds "

@(private = "file")
build_row :: proc(rows: Db_Rows) -> Build_Row {
	return {
		id = db_col_int(rows, 0),
		handle = db_col_text(rows, 1),
		definition = db_col_text(rows, 2),
		provider = db_col_text(rows, 3),
		node = db_col_text(rows, 4),
		why = db_col_text(rows, 5),
		started = db_col_int(rows, 6),
		ended = db_col_int(rows, 7),
		result = db_col_text(rows, 8),
		template = db_col_text(rows, 9),
		error = db_col_text(rows, 10),
	}
}

// builds_recent returns the latest builds, the newest first.
builds_recent :: proc(db: Db, limit: int) -> (list: []Build_Row, err: string) {
	out := make([dynamic]Build_Row, 0, limit, context.temp_allocator)
	rows: Db_Rows
	if rows, err = db_query(db, BUILD_SELECT + "ORDER BY started DESC, id DESC LIMIT ?", i64(limit)); err != "" {
		return
	}
	defer db_done(&rows)
	for {
		found: bool
		if found, err = db_next(&rows); err != "" || !found {
			return out[:], err
		}
		append(&out, build_row(rows))
	}
}

// build_find returns one build with its log.
build_find :: proc(db: Db, handle: string) -> (b: Build_Row, output: string, found: bool, err: string) {
	rows: Db_Rows
	if rows, err = db_query(db, "SELECT id, handle, definition, provider, node, why, started, ended, result, template, error, log FROM builds WHERE handle = ?", handle); err != "" {
		return
	}
	defer db_done(&rows)
	if found, err = db_next(&rows); err != "" || !found {
		return
	}
	return build_row(rows), db_col_text(rows, 11), true, ""
}

@(private = "file")
place :: proc(provider, node: string) -> string {
	return fmt.tprintf("%s, %s", provider, node) if node != "" else provider
}

@(private = "file")
build_badge :: proc(b: Build_Row, stopping := false) -> Raw {
	switch {
	case b.ended == 0 && stopping: return badge(.Neutral, "Stopping")
	case b.ended == 0: return badge(.Neutral, "Building")
	case b.result == "ok": return badge(.Good, "Built")
	case b.result == "stopped": return badge(.Neutral, "Stopped")
	}
	return badge(.Critical, "Failed")
}

// target_of finds the target a build runs for. The caller holds s.mu.
target_of :: proc(s: ^Shared_Snapshot, handle: string) -> (t: Target_View, found: bool) {
	if s.cur != nil && handle != "" {
		for v in s.cur.targets {
			if v.building == handle {
				return v, true
			}
		}
	}
	return
}

// target_find finds a target by what it is. The caller holds s.mu.
target_find :: proc(s: ^Shared_Snapshot, definition, provider, node: string) -> (t: Target_View, found: bool) {
	if s.cur != nil {
		for v in s.cur.targets {
			if v.definition == definition && v.provider == provider && v.node == node {
				return v, true
			}
		}
	}
	return
}

@(private = "file")
asked_for :: proc(s: ^Shared_Snapshot, t: Target_View) -> bool {
	for a in s.build_asks {
		if a.definition == t.definition && a.provider == t.provider && a.node == t.node {
			return true
		}
	}
	return false
}

// builds_notice says that builds keep the configuration as it is, with the button that stops them;
// it writes nothing if none runs. The caller holds s.mu.
builds_notice :: proc(b: ^strings.Builder, s: ^Shared_Snapshot) {
	if builds_active(s) == 0 {
		return
	}
	html(b, `<div class="notice warning" role="status"><p>`)
	n := 0
	if s.cur != nil {
		for t in s.cur.targets {
			if t.building != "" {
				html(b, `Template {} is being built on {}{}. `, t.definition, place(t.provider, t.node), " (stopping)" if t.stopping else "")
				n += 1
			}
		}
	}
	if n == 0 {
		html(b, `A template build is about to start. `)
	}
	html(b, `Until that is done the configuration can't be saved and OrcJo can't restart: a restart would cut the build off. See <a href="/templates">Templates</a>.</p><form method="post" action="/templates/builds/stop"><input type="hidden" name="all" value="1"><button>Stop building</button></form></div>`)
}

// templates_intro is above the lists, where it is not replaced.
templates_intro :: proc(viewer: bool) -> string {
	b := page_builder()
	html(&b, TEMPLATES_INTRO, Raw("") if viewer else Raw(` What OrcJo builds itself, and when, is in the <a href="/config">configuration</a>.`))
	return strings.to_string(b)
}

@(private = "file")
TEMPLATES_INTRO :: `<p class="lead">What OrcJo makes its machines from. A pool that names a definition, such as <code>templates = @fedora-45</code>, uses the newest template built for it on each node, so a new build takes over by itself.{}</p>
`

// render_templates is called with s.mu held, like render_machines. builds are the latest ones.
render_templates :: proc(s: ^Shared_Snapshot, builds: []Build_Row, z: Zone, now: time.Time, viewer := false) -> string {
	b := page_builder()
	cur := s.cur
	if cur == nil {
		return render_no_poll_yet(&b, s, now)
	}
	unix := time.time_to_unix(now)
	if late(s, now) {
		html(&b, `<p class="notice critical" role="alert">OrcJo has not finished a poll for {}. This list is that old.</p>`, short_duration(seconds_since(cur.at, now)))
	}
	if note := restart_note(s); note != "" {
		html(&b, `<p class="notice" role="status">{}</p>`, note)
	}
	for p in cur.providers {
		if p.err != "" {
			html(&b, `<p class="notice critical" role="alert">Provider {} does not answer, so what is known of its templates is missing here.</p>`, p.name)
		}
	}
	for p in cur.pools {
		if p.no_template {
			html(&b, `<p class="notice critical" role="alert">Pool {} has nothing to make machines from: no template is built for {}.</p>`, p.name, strings.join(p.definitions, ", ", context.temp_allocator))
		}
	}

	// What OrcJo builds.
	if len(cur.targets) > 0 {
		html(&b, `<section class="card"><h2>What OrcJo builds</h2><div class="scroll"><table>
<thead><tr><th>Definition</th><th>Where</th><th>Newest template</th><th>Next build</th><th>State</th><th></th></tr></thead><tbody>`)
		for t in cur.targets {
			down := false
			for p in cur.providers {
				down |= p.name == t.provider && p.err != ""
			}
			asked := asked_for(s, t)
			html(&b, `<tr><td class="nowrap"><code>@{}</code> <small>{}</small></td><td class="nowrap">{}</td><td class="time">`, t.definition, t.base, place(t.provider, t.node))
			switch {
			case down:
				html(&b, `<span class="empty">not known</span>`)
			case t.template == "":
				html(&b, `<span class="empty">none yet</span>`)
			case:
				html(&b, `<strong>{}</strong> <small>built {} ago</small>`, t.template, short_duration(unix - t.built))
			}
			html(&b, `</td><td class="time">`)
			switch {
			case t.schedule == "":
				html(&b, `<span class="empty">only when asked</span>`)
			case t.building != "" || down:
				html(&b, `<small>{}</small>`, t.schedule)
			case t.next > unix:
				html(&b, `{} <small>{}</small>`, when_text(z, t.next), t.schedule)
			case time.diff(now, t.retry_at) > 0:
				html(&b, `in {} <small>{}</small>`, short_duration(seconds_since(now, t.retry_at)), "after the failure" if t.failed != "" else "after it was stopped")
			case:
				html(&b, `now <small>{}</small>`, t.schedule)
			}
			html(&b, `</td><td>`)
			switch {
			case t.building != "":
				html(&b, `{}<small>{}, for {}. <a href="/templates/builds/{}">Show the log</a></small>`, badge(.Neutral, "Stopping" if t.stopping else "Building"), t.step, short_duration(seconds_since(t.since, now)), t.building)
			case t.waits != "" && !down:
				html(&b, `{}<small>{}</small>`, badge(.Neutral, "Build waits"), t.waits)
			case asked:
				html(&b, `{}`, badge(.Neutral, "Build asked for"))
			case t.failed != "":
				html(&b, `{}<small class="error">{} ago: {}</small>`, badge(.Critical, "Last build failed"), short_duration(seconds_since(t.failed_at, now)), t.failed)
			case down:
				html(&b, `{}`, badge(.Neutral, "Not known"))
			case t.template == "":
				html(&b, `{}`, badge(.Warning, "Not built yet"))
			case:
				html(&b, `{}`, badge(.Good, "Built"))
			}
			html(&b, `</td><td>`)
			if t.building == "" && !asked && !down && s.restart_at == {} && !viewer {
				html(
					&b,
					`<form method="post" action="/templates/build"><input type="hidden" name="definition" value="{}"><input type="hidden" name="provider" value="{}"><input type="hidden" name="node" value="{}"><button class="small" aria-label="Build template {} on {} now">Build now</button></form>`,
					t.definition, t.provider, t.node, t.definition, place(t.provider, t.node),
				)
			}
			html(&b, `</td></tr>`)
		}
		html(&b, `</tbody></table></div></section>`)
	}

	// The templates there are.
	html(&b, `<section class="card"><h2>Templates</h2>`)
	if len(cur.templates) == 0 {
		html(&b, `<p class="empty">No templates.</p>`)
	} else {
		html(&b, `<div class="scroll"><table>
<thead><tr><th>Template</th><th>Definition</th><th>Where</th><th>Built</th><th>State</th><th>Pools</th><th class="num">Machines</th><th></th></tr></thead><tbody>`)
		for t in cur.templates {
			// Names and times stay on one line: a narrow window scrolls the table sideways instead.
			html(&b, `<tr><td class="nowrap"><strong>{}</strong></td><td>`, t.id)
			if t.definition != "" {
				html(&b, `<code>@{}</code>`, t.definition)
			} else {
				html(&b, `<span class="empty">none</span>`)
			}
			html(&b, `</td><td class="nowrap">{}</td><td class="time">`, place(t.provider, t.node))
			if t.built > 0 {
				html(&b, `{} <small>{} ago</small>`, when_text(z, t.built), short_duration(unix - t.built))
			} else {
				html(&b, `<span class="empty">not known</span>`)
			}
			key := template_key(t.provider, t.node, t.id)
			_, leaving := s.template_removals[key]
			mark, marked := s.template_marks[key]
			state: Raw
			switch {
			case leaving: state = badge(.Neutral, "Being removed")
			case marked: state = badge(.Neutral, "Being set aside" if mark.reject else "Being taken back")
			case t.state == .Used: state = badge(.Good, "In use")
			case t.state == .Rejected: state = badge(.Warning, "Set aside")
			case t.state == .Replaced: state = badge(.Neutral, "Replaced by a newer one")
			case: state = badge(.Neutral, "Not used")
			}
			html(&b, `</td><td>{}</td><td>`, state)
			for name, i in t.pools {
				// A list of pools may break between two names, not inside one.
				html(&b, `{}<span class="nowrap">{}</span>`, ", " if i > 0 else "", name)
			}
			html(&b, `</td><td class="num">{}</td><td>`, t.machines)
			if t.state == .Used && !leaving && !marked && can_go_back(s, t) && !viewer {
				html(&b, `<a href="/templates/back?template={}" aria-label="Go back from template {} to the one before">Go back</a>`, url_escape_string(key), t.id)
			}
			if t.rejected && !leaving && !marked && !viewer {
				html(&b, `<form method="post" action="/templates/back"><input type="hidden" name="template" value="{}"><input type="hidden" name="again" value="1"><button class="small" aria-label="Use template {} again">Use again</button></form>`, key, t.id)
			}
			if removable_template(t) && !leaving && !template_next_up(s, t) && !viewer {
				html(&b, `<a href="/templates/remove?template={}" aria-label="Remove template {}">Remove</a>`, url_escape_string(key), t.id)
			}
			html(&b, `</td></tr>`)
		}
		html(&b, `</tbody></table></div>`)
	}
	html(&b, `</section>`)

	// What was built.
	if len(builds) > 0 {
		html(&b, `<section class="card"><h2>Builds</h2><div class="scroll"><table>
<thead><tr><th>Started</th><th>Definition</th><th>Where</th><th>Asked for by</th><th>Took</th><th>Result</th><th></th></tr></thead><tbody>`)
		for r in builds {
			t, _ := target_of(s, r.handle)
			html(&b, `<tr><td class="time">{}</td><td><code>@{}</code></td><td class="nowrap">{}</td><td>{}</td><td class="nowrap">{}</td><td>{}`, when_text(z, r.started), r.definition, place(r.provider, r.node), r.why if r.why != "" else "the schedule", exact_duration((r.ended if r.ended != 0 else unix) - r.started), build_badge(r, t.stopping))
			if r.result == "failed" {
				html(&b, `<small class="error">{}</small>`, r.error)
			}
			html(&b, `</td><td><a href="/templates/builds/{}" aria-label="Log of the build of {} on {}">Log</a></td></tr>`, r.handle, r.definition, place(r.provider, r.node))
		}
		html(&b, `</tbody></table></div></section>`)
	}
	zone_note(&b, z)
	footer(&b, s, now)
	return strings.to_string(b)
}

// build_view is the page of one build, with its log. The caller holds s.mu.
build_view :: proc(s: ^Shared_Snapshot, r: Build_Row, output: string, z: Zone, now: time.Time, viewer := false) -> Page {
	b := page_builder()
	unix := time.time_to_unix(now)
	t, running := target_of(s, r.handle)
	_, asked := s.build_stops[r.handle]
	stopping := t.stopping || asked
	html(&b, `<section class="card"><div class="title"><h2>Build of {} on {}</h2>{}</div><dl class="facts">`, r.definition, place(r.provider, r.node), build_badge(r, stopping))
	html(&b, `<dt>Asked for by</dt><dd>{}</dd><dt>Started</dt><dd>{}</dd>`, r.why if r.why != "" else "the schedule", when_text(z, r.started, true))
	if r.ended != 0 {
		html(&b, `<dt>Ended</dt><dd>{}, after {}</dd>`, when_text(z, r.ended, true), exact_duration(r.ended - r.started))
	} else {
		html(&b, `<dt>Running for</dt><dd>{}</dd>`, exact_duration(unix - r.started))
		if running {
			html(&b, `<dt>Now</dt><dd>{}</dd>`, t.step)
		}
	}
	if r.template != "" {
		html(&b, `<dt>Template</dt><dd>{}</dd>`, r.template)
	}
	if r.error != "" && r.result == "failed" {
		html(&b, `<dt>Why it failed</dt><dd class="error">{}</dd>`, r.error)
	}
	html(&b, `</dl>`)
	if r.ended == 0 && running && !stopping && !viewer {
		html(&b, `<form method="post" action="/templates/builds/stop"><input type="hidden" name="handle" value="{}"><div class="buttons"><button>Stop the build</button></div></form>`, r.handle)
	}
	html(&b, `</section><section class="card"><h2>Log</h2>`)
	if output == "" {
		html(&b, `<p class="empty">Nothing yet.</p>`)
	} else {
		html(&b, `<pre tabindex="0" aria-label="The build's log">{}</pre>`, output)
	}
	html(&b, `</section>`)
	zone_note(&b, z)
	return Page {
		menu  = .Templates,
		title = "Templates",
		path  = fmt.tprintf("/templates/builds/%s", r.handle) if r.ended == 0 else "", // an ended one no longer changes
		fixed = `<p class="back"><a href="/templates">Templates</a></p>`,
		live  = strings.to_string(b),
	}
}

// removable_template: one that OrcJo's tags say it built, that no pool uses and that no machine is
// made from. The main loop checks the same again (tidy_templates).
removable_template :: proc(t: Template_View) -> bool {
	return t.definition != "" && t.state != .Used && t.machines == 0
}

// can_go_back: there is a template before this one, and nobody is removing it. The caller holds s.mu.
can_go_back :: proc(s: ^Shared_Snapshot, t: Template_View) -> bool {
	return t.before != "" && template_key(t.provider, t.node, t.before) not_in s.template_removals
}

// template_next_up: someone has just asked to go back to this template, so it must stay. The caller
// holds s.mu.
template_next_up :: proc(s: ^Shared_Snapshot, t: Template_View) -> bool {
	for v in s.cur.templates {
		if v.before == t.id && v.provider == t.provider && v.node == t.node {
			if mark, marked := s.template_marks[template_key(v.provider, v.node, v.id)]; marked && mark.reject {
				return true
			}
		}
	}
	return false
}

// removable_template_find finds a removable template by its key. The caller holds s.mu.
removable_template_find :: proc(s: ^Shared_Snapshot, key: string) -> (t: Template_View, ok: bool) {
	if s.cur == nil {
		return
	}
	for v in s.cur.templates {
		if removable_template(v) && template_key(v.provider, v.node, v.id) == key && !template_next_up(s, v) {
			return v, true
		}
	}
	return
}

// template_find finds a template by its key. The caller holds s.mu.
template_find :: proc(s: ^Shared_Snapshot, key: string) -> (t: Template_View, ok: bool) {
	if s.cur == nil {
		return
	}
	for v in s.cur.templates {
		if template_key(v.provider, v.node, v.id) == key {
			return v, true
		}
	}
	return
}

// template_back_view asks whether to set a template aside. The caller holds s.mu.
template_back_view :: proc(s: ^Shared_Snapshot, key: string, z: Zone) -> (page: Page, ok: bool) {
	t := template_find(s, key) or_return
	if !can_go_back(s, t) {
		return
	}
	before, _ := template_find(s, template_key(t.provider, t.node, t.before))
	b := page_builder()
	html(&b, `<section class="card form"><h2>Go back to template {}?</h2>`, t.before)
	html(&b, `<p>Pools that use <code>@{}</code> on {} make their next machines from {}{} again, and not from {}{}. Warm machines are replaced. Jobs that are running go on.</p>`, t.definition, place(t.provider, t.node), t.before, fmt.tprintf(" (built on %s)", when_text(z, before.built)) if before.built > 0 else "", t.id, fmt.tprintf(" (built on %s)", when_text(z, t.built)) if t.built > 0 else "")
	html(&b, `<p>{} stays, set aside, until a newer template takes its place. You can use it again on the Templates page. The schedule builds the next one when it is due, not sooner.</p>`, t.id)
	html(&b, `<form method="post" action="/templates/back"><input type="hidden" name="template" value="{}"><div class="buttons"><button class="primary">Go back</button><a href="/templates">Cancel</a></div></form></section>`, key)
	return Page{menu = .Templates, title = "Templates", fixed = `<p class="back"><a href="/templates">Templates</a></p>`, live = strings.to_string(b)}, true
}

// template_removal_view asks whether to remove a template. The caller holds s.mu.
template_removal_view :: proc(s: ^Shared_Snapshot, key: string, z: Zone) -> (page: Page, ok: bool) {
	t := removable_template_find(s, key) or_return
	b := page_builder()
	html(&b, `<section class="card form"><h2>Remove template {}?</h2>`, t.id)
	html(&b, `<p>It is on {}, built for <code>@{}</code>{}. No pool uses it and no machine is made from it.</p>`, place(t.provider, t.node), t.definition, fmt.tprintf(" on %s", when_text(z, t.built)) if t.built > 0 else "")
	if t.state == .Replaced {
		html(&b, `<p>A newer template has replaced it. Without it there is one less to go back to.</p>`)
	} else {
		html(&b, `<p class="notice warning" role="status">It is the newest one of its definition there. If that definition has a schedule, OrcJo builds a new one in its place.</p>`)
	}
	html(&b, `<p>It is gone for good: its disk or image is deleted.</p><form method="post" action="/templates/remove"><input type="hidden" name="template" value="{}"><div class="buttons"><button class="primary">Remove it</button><a href="/templates">Keep it</a></div></form></section>`, key)
	return Page{menu = .Templates, title = "Templates", fixed = `<p class="back"><a href="/templates">Templates</a></p>`, live = strings.to_string(b)}, true
}
