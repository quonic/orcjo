package orcjo

// The web interface's pages, as HTML. Nothing here knows about HTTP. Pages are allocated with
// context.temp_allocator.

import "core:encoding/entity"
import "core:fmt"
import "core:strings"
import "core:time"

// Raw is HTML that goes into a page as it is. Everything else html() is given is escaped.
Raw :: distinct string

// html writes tmpl to b, with each {} replaced by the next argument. Job names, labels and error
// messages come from outside, so always pass them as arguments, never as part of tmpl.
html :: proc(b: ^strings.Builder, tmpl: string, args: ..any) {
	rest := tmpl
	for arg in args {
		head, sep, tail := strings.partition(rest, "{}")
		assert(sep != "", "html: more arguments than {}")
		strings.write_string(b, head)
		if raw, ok := arg.(Raw); ok {
			strings.write_string(b, string(raw))
		} else {
			text, _ := entity.escape_html(fmt.tprint(arg), context.temp_allocator)
			strings.write_string(b, text)
		}
		rest = tail
	}
	assert(!strings.contains(rest, "{}"), "html: fewer arguments than {}")
	strings.write_string(b, rest)
}

Menu :: enum {
	None,
	Overview,
	Machines,
	Templates,
	Jobs,
	Stats,
	Config,
}

@(private = "file")
Menu_Item :: struct {
	menu:        Menu,
	path, title: string,
}

@(private = "file", rodata)
menu_items := [?]Menu_Item{{.Overview, "/", "Overview"}, {.Machines, "/machines", "Machines"}, {.Templates, "/templates", "Templates"}, {.Jobs, "/jobs", "Jobs"}, {.Stats, "/stats", "Statistics"}, {.Config, "/config", "Configuration"}}

// Page is a page with the menu.
Page :: struct {
	menu:  Menu,
	title: string,
	path:  string, // where the browser asks for live again every few seconds; "" if never
	fixed: string, // HTML above live, which is not replaced
	live:  string, // HTML
}

page_builder :: proc() -> strings.Builder {
	return strings.builder_make(0, 8 * 1024, context.temp_allocator)
}

@(private = "file")
page_start :: proc(b: ^strings.Builder, title: string) {
	html(
		b,
		`<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="color-scheme" content="light dark">
<meta name="htmx-config" content='{"noSwap": [204, 304, "4xx", "5xx"], "includeIndicatorCSS": false, "history": false}'>
<title>{} · OrcJo</title>
<link rel="icon" type="image/svg+xml" href="/static/icon.svg?v={}">
<link rel="stylesheet" href="/static/app.css?v={}">
<script src="/static/htmx.min.js?v={}" defer></script>
<script src="/static/app.js?v={}" defer></script>
</head>
`,
		title,
		asset_version,
		asset_version,
		asset_version,
		asset_version,
	)
}

// ---- pages with the menu ----

@(private = "file")
shell_start :: proc(b: ^strings.Builder, s: Session, menu: Menu, title: string) {
	page_start(b, title)
	html(
		b,
		`<body class="shell">
<a class="skip" href="#main">Skip to content</a>
<nav class="side" aria-label="Main">
<a class="brand" href="/"><img src="/static/icon.svg?v={}" alt="" width="28" height="28">OrcJo</a>
<ul>
`,
		asset_version,
	)
	for item in menu_items {
		if item.menu == .Config && !s.admin {
			continue
		}
		html(b, `<li><a href="{}"{}>{}</a></li>`, item.path, Raw(` aria-current="page"`) if item.menu == menu else Raw(""), item.title)
	}
	html(
		b,
		`</ul>
</nav>
<header class="top">
<h1>{}</h1>
<details class="user">
<summary>{}</summary>
<div class="menu">
{}<a href="/account">Account settings</a>
<form method="post" action="/logout"><button>Sign out</button></form>
</div>
</details>
</header>
<main id="main">
`,
		title,
		s.user,
		Raw(`<a href="/accounts">Accounts</a>`) if s.admin else Raw("<small>You can look at everything here, and change nothing.</small>"),
	)
}

@(private = "file")
shell_end :: proc(b: ^strings.Builder) {
	html(b, "</main>\n</body>\n</html>\n")
}

render_page :: proc(s: Session, page: Page) -> string {
	b := page_builder()
	shell_start(&b, s, page.menu, page.title)
	if page.path != "" {
		html(
			&b,
			`<p id="lost" class="notice critical" role="alert" hidden>OrcJo does not answer. What you see below is old; it updates when OrcJo is back.</p>
{}<div id="live" hx-get="{}" hx-trigger="every 5s" hx-swap="innerMorph">
{}</div>
`,
			Raw(page.fixed),
			page.path,
			Raw(page.live),
		)
	} else {
		html(&b, "{}<div id=\"live\">\n{}</div>\n", Raw(page.fixed), Raw(page.live))
	}
	shell_end(&b)
	return strings.to_string(b)
}

render_account :: proc(s: Session, problem: string, changed: bool) -> string {
	b := page_builder()
	shell_start(&b, s, .None, "Account settings")
	if s.forgejo {
		html(&b, `<section class="card narrow"><h2>{}</h2><p>You sign in with Forgejo: your password is there. OrcJo's configuration says what you may do here, and OrcJo looks at that and at your teams in Forgejo each time you sign in, at least once a day.</p></section>`, s.user)
		shell_end(&b)
		return strings.to_string(b)
	}
	html(&b, `<section class="card narrow"><h2>Change password</h2>`)
	if changed {
		html(&b, `<p class="notice good" role="status">Your password is changed. Any other sessions you had are signed out.</p>`)
	}
	form_problem(&b, problem)
	html(
		&b,
		`<form method="post" action="/account/password">
<input type="text" name="name" value="{}" autocomplete="username" hidden>
<label>Current password<input type="password" name="old" autocomplete="current-password" required></label>
<label>New password<input type="password" name="password" autocomplete="new-password" minlength="{}" required></label>
<label>New password again<input type="password" name="repeated" autocomplete="new-password" required></label>
<button class="primary">Change password</button>
</form></section>
`,
		s.user,
		PASSWORD_MIN,
	)
	shell_end(&b)
	return strings.to_string(b)
}

// ---- pages without the menu ----

@(private = "file")
form_problem :: proc(b: ^strings.Builder, problem: string) {
	if problem != "" {
		html(b, `<p class="notice critical" role="alert">{}</p>`, problem)
	}
}

@(private = "file")
front_start :: proc(b: ^strings.Builder, title: string) {
	page_start(b, title)
	html(b, `<body class="front">
<main class="card">
<img src="/static/icon.svg?v={}" alt="" width="48" height="48">
<h1>{}</h1>
`, asset_version, title)
}

render_login :: proc(name, problem: string, forgejo := false) -> string {
	b := page_builder()
	front_start(&b, "Sign in to OrcJo")
	form_problem(&b, problem)
	if forgejo {
		html(&b, `<a class="primary" href="/login/forgejo">Sign in with Forgejo</a>
<p class="foot">Or with an account of OrcJo's own:</p>
`)
	}
	html(
		&b,
		`<form method="post" action="/login">
<label>User name<input name="name" value="{}" autocomplete="username" autocapitalize="none" required{}></label>
<label>Password<input type="password" name="password" autocomplete="current-password" required{}></label>
<button class="primary">Sign in</button>
</form>
</main></body></html>
`,
		name,
		Raw(" autofocus") if name == "" else Raw(""),
		Raw(" autofocus") if name != "" else Raw(""),
	)
	return strings.to_string(b)
}

render_setup :: proc(name, problem: string) -> string {
	b := page_builder()
	front_start(&b, "Set up OrcJo")
	form_problem(&b, problem)
	html(
		&b,
		`<p>Make an administrator account. OrcJo wrote the setup code to its log when it started:</p>
<pre>journalctl -u orcjo | grep "setup code"</pre>
<form method="post" action="/setup">
<label>Setup code<input name="code" autocomplete="off" autocapitalize="none" spellcheck="false" required autofocus></label>
<label>User name<input name="name" value="{}" autocomplete="username" autocapitalize="none" required></label>
<label>Password, at least {} characters<input type="password" name="password" autocomplete="new-password" minlength="{}" required></label>
<label>Password again<input type="password" name="repeated" autocomplete="new-password" required></label>
<button class="primary">Make account</button>
</form>
</main></body></html>
`,
		name,
		PASSWORD_MIN,
		PASSWORD_MIN,
	)
	return strings.to_string(b)
}

// ---- live parts ----

Level :: enum {
	Good,
	Warning,
	Critical,
	Neutral,
}

// badge is a status: never color alone, always with a symbol and words.
badge :: proc(level: Level, text: string) -> Raw {
	b := strings.builder_make(context.temp_allocator)
	class, symbol: string
	switch level {
	case .Good: class, symbol = "good", "✓"
	case .Warning: class, symbol = "warning", "!"
	case .Critical: class, symbol = "critical", "✕"
	case .Neutral: class, symbol = "neutral", "•"
	}
	html(&b, `<span class="badge {}"><span class="dot" aria-hidden="true">{}</span>{}</span>`, class, symbol, text)
	return Raw(strings.to_string(b))
}

// short_duration: the two largest units, as "2 h 5 min".
short_duration :: proc(seconds: i64) -> string {
	s := max(seconds, 0)
	switch {
	case s < 60:
		return fmt.tprintf("%d s", s)
	case s < 3600:
		return fmt.tprintf("%d min", s / 60)
	case s < 86400:
		return fmt.tprintf("%d h %d min", s / 3600, s % 3600 / 60)
	}
	return fmt.tprintf("%d d %d h", s / 86400, s % 86400 / 3600)
}

// late: whether the last poll ended so long ago that the daemon must be stuck.
late :: proc(s: ^Shared_Snapshot, now: time.Time) -> bool {
	last := s.cur.at if s.cur != nil else s.started
	return time.diff(last, now) > max(60 * time.Second, 5 * time.Duration(s.poll_interval) * time.Second)
}

seconds_since :: proc(t, now: time.Time) -> i64 {
	return i64(time.duration_seconds(time.diff(t, now)))
}

JOBS_SHOWN :: 100 // waiting jobs on the Overview page, at most

// shown_jobs returns the places in jobs of those to show: first the ones a pool can run.
@(private = "file")
shown_jobs :: proc(jobs: []Job_View) -> []int {
	out := make([dynamic]int, 0, len(jobs), context.temp_allocator)
	for unserved in ([2]bool{false, true}) {
		for j, i in jobs {
			if (j.state == .Unserved) == unserved {
				append(&out, i)
			}
		}
	}
	return out[:min(len(out), JOBS_SHOWN)]
}

render_no_poll_yet :: proc(b: ^strings.Builder, s: ^Shared_Snapshot, now: time.Time) -> string {
	if late(s, now) {
		html(b, `<p class="notice critical" role="alert">OrcJo started {} ago and has not finished its first poll. Its log may say why.</p>`, short_duration(seconds_since(s.started, now)))
	} else {
		html(b, `<p class="notice">OrcJo has just started. This page fills in after its first poll.</p>`)
	}
	return strings.to_string(b^)
}

// render_overview is called with s.mu held, like render_machines.
render_overview :: proc(s: ^Shared_Snapshot, now: time.Time, viewer := false) -> string {
	b := page_builder()
	cur := s.cur
	if cur == nil {
		return render_no_poll_yet(&b, s, now)
	}

	// What needs attention.
	down, failing := 0, 0
	for p in cur.providers {
		down += int(p.err != "")
	}
	for p in cur.pools {
		failing += int(p.failing || p.no_template)
	}
	for t in cur.targets {
		failing += int(t.failed != "")
	}
	stuck := late(s, now)
	forgejo_bad := cur.forgejo_checked && cur.forgejo_err != ""
	if note := restart_note(s); note != "" {
		html(&b, `<p class="notice" role="status">{}</p>`, note)
	}
	if !stuck && down == 0 && failing == 0 && !forgejo_bad {
		html(&b, `<p class="notice good" role="status">Everything is working{}.</p>`, ", except what is paused" if len(s.paused) > 0 else "")
	}
	if stuck {
		html(&b, `<p class="notice critical" role="alert">OrcJo has not finished a poll for {}, so no job starts. Its log may say why.</p>`, short_duration(seconds_since(cur.at, now)))
	}
	if forgejo_bad {
		html(&b, `<p class="notice critical" role="alert">OrcJo cannot read the waiting jobs from Forgejo, so it starts no new ones.</p>`)
	}
	for p in cur.providers {
		if p.err != "" {
			html(&b, `<p class="notice critical" role="alert">Provider {} does not answer. Its pools take no jobs until it does.</p>`, p.name)
		}
	}
	for p in cur.pools {
		if by, paused := s.paused[p.name]; paused {
			html(&b, `<p class="notice" role="status">{} paused pool {} {} ago. It gets no jobs and keeps no warm machines. {}</p>`, by.user, p.name, short_duration(time.time_to_unix(now) - by.at), fmt.tprintf("%d still at work.", p.jobs + p.starting) if p.jobs + p.starting > 0 else "Nothing is running in it." if p.provider_ok else "")
		}
		if p.failing {
			html(&b, `<p class="notice warning" role="status">A launch in pool {} failed in the last few minutes. Other pools go first for now.</p>`, p.name)
		}
		if p.no_template {
			html(&b, `<p class="notice critical" role="alert">Pool {} has nothing to make machines from: no template is built for {}. Its jobs wait, or go to another pool. See <a href="/templates">Templates</a>.</p>`, p.name, strings.join(p.definitions, ", ", context.temp_allocator))
		}
	}

	for t in cur.targets {
		if t.failed != "" {
			html(&b, `<p class="notice warning" role="status">The last build of template {} on {}{} failed. Pools that use it go on with the template they have. <a href="/templates">Templates</a> says why.</p>`, t.definition, t.provider, fmt.tprintf(", %s", t.node) if t.node != "" else "")
		}
	}

	// Headline numbers.
	waiting, jobs, starting, warm, slots := 0, 0, 0, 0, 0
	for j in cur.jobs {
		waiting += int(j.state != .Starting && j.state != .Unserved)
	}
	for p in cur.pools {
		jobs += p.jobs
		starting += p.starting
		warm += p.warm
		slots += p.max
	}
	html(&b, `<dl class="tiles">`)
	tile(&b, "Jobs running", fmt.tprint(jobs), fmt.tprintf("of %d slots", slots))
	tile(&b, "Jobs waiting", fmt.tprint(waiting), "for a machine" if cur.forgejo_checked && !forgejo_bad else "not known right now")
	tile(&b, "Machines starting", fmt.tprint(starting), "")
	tile(&b, "Warm machines", fmt.tprint(warm), "ready for a job")
	html(&b, `</dl>`)

	// Pools.
	html(&b, `<section class="card"><h2>Pools</h2><div class="scroll"><table>
<thead><tr><th>Pool</th><th>In use</th><th>Labels</th><th>Provider</th><th>State</th><th></th></tr></thead><tbody>`)
	for p in cur.pools {
		paused := p.name in s.paused
		used := p.jobs + p.starting + p.warm + p.kept
		html(&b, `<tr><td><strong>{}</strong></td><td>`, p.name)
		if p.provider_ok {
			html(&b, `<div class="use"><progress max="{}" value="{}" aria-label="Slots in use in pool {}"></progress><span>{} of {}</span></div>`, max(p.max, 1), min(used, p.max), p.name, used, p.max)
		} else {
			html(&b, `<span class="empty">not known, of {}</span>`, p.max)
		}
		if p.warm_want > 0 && p.provider_ok {
			html(&b, `<small>{} of {} warm</small>`, p.warm, p.warm_want)
		}
		if p.warm_hours != "" {
			html(&b, `<small>none warm now, only {}</small>`, p.warm_hours)
		}
		if p.kept > 0 {
			html(&b, `<small>{} failed, kept</small>`, p.kept)
		}
		html(&b, `</td><td>`)
		for l in p.labels {
			html(&b, `<code>{}</code> `, l)
		}
		state: Raw
		switch {
		case !p.provider_ok: state = badge(.Critical, "Provider down")
		case p.no_template: state = badge(.Critical, "No template")
		case paused: state = badge(.Neutral, "Paused")
		case p.failing: state = badge(.Warning, "Launch failed")
		case used >= p.max: state = badge(.Neutral, "Full")
		case: state = badge(.Good, "Ready")
		}
		html(&b, `</td><td>{}</td><td>{}</td><td>`, p.provider, state)
		if !viewer {
			html(
				&b,
				`<form method="post" action="/pools/pause"><input type="hidden" name="pool" value="{}"><input type="hidden" name="paused" value="{}"><button class="small" aria-label="{} pool {}">{}</button></form>`,
				p.name, 0 if paused else 1, "Resume" if paused else "Pause", p.name, "Resume" if paused else "Pause",
			)
		}
		html(&b, `</td></tr>`)
	}
	html(&b, `</tbody></table></div></section>`)

	// Waiting jobs.
	html(&b, `<section class="card"><h2>Waiting jobs</h2>`)
	switch {
	case !cur.forgejo_checked:
		html(&b, `<p class="empty">Not known: OrcJo asks Forgejo again when a provider answers.</p>`)
	case len(cur.jobs) == 0 && forgejo_bad:
		html(&b, `<p class="empty">Not known: Forgejo did not answer.</p>`)
	case len(cur.jobs) == 0:
		html(&b, `<p class="empty">No jobs are waiting.</p>`)
	case:
		html(&b, `<div class="scroll"><table><thead><tr><th>Job</th><th>Runs on</th><th>State</th></tr></thead><tbody>`)
		for i in shown_jobs(cur.jobs) {
			j := cur.jobs[i]
			html(&b, `<tr><td>`)
			link(&b, j.url, j.name if j.name != "" else fmt.tprintf("Job %d", j.id))
			if j.repo != "" {
				html(&b, ` <small>{}</small>`, j.repo)
			}
			html(&b, `</td><td>`)
			for l in j.labels {
				html(&b, `<code>{}</code> `, l)
			}
			state: Raw
			switch j.state {
			case .Waiting: state = badge(.Neutral, "Waiting")
			case .Starting: state = badge(.Good, "Starting")
			case .Retrying: state = badge(.Warning, "Launch failed, trying again")
			case .Unserved: state = badge(.Neutral, "No pool")
			}
			if j.paused {
				state = badge(.Neutral, "Waiting: its pool is paused")
			}
			html(&b, `</td><td>{}`, state)
			switch {
			case j.state == .Retrying && j.why != "":
				html(&b, `<small class="error">{}</small>`, j.why)
			case j.state == .Unserved:
				html(&b, `<small class="why">{}. Only another runner could take it.</small>`, j.why)
			case j.why != "" && !j.paused:
				html(&b, `<small class="why">{}</small>`, j.why)
			}
			html(&b, `</td></tr>`)
		}
		html(&b, `</tbody></table></div>`)
		if more := max(len(cur.jobs) - JOBS_SHOWN, 0) + cur.jobs_left_out; more > 0 {
			html(&b, `<p class="empty">And {} more.</p>`, more)
		}
	}
	html(&b, `</section>`)

	// Services.
	html(&b, `<section class="card"><h2>Services</h2><div class="scroll"><table>
<thead><tr><th>Service</th><th>State</th><th>Machines</th><th>Last answer</th></tr></thead><tbody><tr><td><strong>Forgejo</strong></td><td>`)
	switch {
	case !cur.forgejo_checked: html(&b, `{}`, badge(.Neutral, "Not checked"))
	case forgejo_bad: html(&b, `{}<small class="error">{}</small>`, badge(.Critical, "Failing"), cur.forgejo_err)
	case: html(&b, `{}`, badge(.Good, "Working"))
	}
	html(&b, `</td><td></td><td>{}</td></tr>`, "never" if cur.forgejo_ok_at == {} else fmt.tprintf("%s ago", short_duration(seconds_since(cur.forgejo_ok_at, now))))
	for p in cur.providers {
		html(&b, `<tr><td><strong>{}</strong> <small>{}</small></td><td>`, p.name, p.type)
		if p.err != "" {
			html(&b, `{}<small class="error">{}</small></td><td></td>`, badge(.Critical, "Not answering"), p.err)
		} else {
			html(&b, `{}</td><td class="num">{}`, badge(.Good, "Working"), p.machines)
			if p.memory != "" {
				html(&b, `<small>memory: {}</small>`, p.memory)
			}
			html(&b, `</td>`)
		}
		html(&b, `<td>{}</td></tr>`, "never" if p.ok_at == {} else fmt.tprintf("%s ago", short_duration(seconds_since(p.ok_at, now))))
	}
	html(&b, `</tbody></table></div></section>`)
	footer(&b, s, now)
	return strings.to_string(b)
}

tile :: proc(b: ^strings.Builder, name, value, note: string) {
	html(b, `<div><dt>{}</dt><dd>{}<small>{}</small></dd></div>`, name, value, note)
}

// link only makes links to web addresses.
link :: proc(b: ^strings.Builder, url, text: string) {
	if strings.has_prefix(url, "https://") || strings.has_prefix(url, "http://") {
		html(b, `<a href="{}" target="_blank" rel="noreferrer">{}</a>`, url, text)
	} else {
		html(b, `{}`, text)
	}
}

footer :: proc(b: ^strings.Builder, s: ^Shared_Snapshot, now: time.Time) {
	html(
		b,
		`<p class="foot">Last poll {} ago, took {}. OrcJo {} started {} ago.</p>
`,
		short_duration(seconds_since(s.cur.at, now)),
		fmt.tprintf("%.1f s", time.duration_seconds(s.cur.took)),
		VERSION,
		short_duration(seconds_since(s.started, now)),
	)
}

render_machines :: proc(s: ^Shared_Snapshot, now: time.Time, viewer := false) -> string {
	b := page_builder()
	cur := s.cur
	if cur == nil {
		return render_no_poll_yet(&b, s, now)
	}
	if late(s, now) {
		html(&b, `<p class="notice critical" role="alert">OrcJo has not finished a poll for {}. This list is that old.</p>`, short_duration(seconds_since(cur.at, now)))
	}
	for p in cur.providers {
		if p.err != "" {
			html(&b, `<p class="notice critical" role="alert">Provider {} does not answer, so its machines are missing here.</p>`, p.name)
		}
	}
	html(&b, `<section class="card">`)
	if len(cur.machines) == 0 {
		html(&b, `<p class="empty">No machines right now. OrcJo makes one when a job is waiting.</p>`)
	} else {
		html(&b, `<div class="scroll"><table>
<thead><tr><th>Machine</th><th>Pool</th><th>State</th><th>Time</th><th>Job</th><th>Where</th><th></th></tr></thead><tbody>`)
		for m in cur.machines {
			html(&b, `<tr><td>`)
			if m.id != "" {
				html(&b, `<strong>{}</strong>`, m.id)
			} else {
				html(&b, `<span class="empty">being made</span>`)
			}
			state: Raw
			switch m.state {
			case .Running: state = badge(.Good, "Running a job")
			case .Starting: state = badge(.Neutral, "Starting for a job")
			case .Warm: state = badge(.Good, "Warm")
			case .Warming: state = badge(.Neutral, "Getting warm")
			case .Stopped: state = badge(.Neutral, "Finished")
			case .Kept: state = badge(.Warning, "Failed, kept for a look")
			}
			key := fmt.tprintf("%s/%s", m.provider, m.id)
			order, leaving := s.removals[key]
			if leaving = leaving && order.handle == m.handle; leaving {
				state = badge(.Neutral, "Being removed")
			}
			html(&b, `</td><td>{}</td><td>{}</td><td>{}</td><td>`, m.pool, state, "" if m.id == "" || m.state == .Stopped else fmt.tprintf("%s left", short_duration(m.seconds)) if m.state == .Kept else short_duration(m.seconds))
			if m.repo != "" {
				link(&b, fmt.tprintf("%s/%s/actions", s.forgejo_url, m.repo), m.repo)
			}
			if m.job_id != 0 {
				html(&b, ` <small>job {}</small>`, m.job_id)
			}
			html(&b, `</td><td>{}{}</td><td>`, m.provider, fmt.tprintf(", %s", m.node) if m.node != "" else "")
			if removable(m) && !leaving && !viewer {
				html(&b, `<a href="/machines/remove?machine={}&amp;job={}" aria-label="Remove machine {}">Remove</a>`, url_escape_string(key), url_escape_string(m.handle), m.id)
			}
			html(&b, `</td></tr>`)
		}
		html(&b, `</tbody></table></div>`)
	}
	html(&b, `</section>`)
	footer(&b, s, now)
	return strings.to_string(b)
}

// removable: not while a launch or a refill is still working on it; that ends by itself.
@(private = "file")
removable :: proc(m: Machine_View) -> bool {
	return m.id != "" && (m.state == .Running || m.state == .Warm || m.state == .Kept)
}

// removable_machine finds a machine by its key and its job's handle ("" for a warm one). The
// caller holds s.mu.
removable_machine :: proc(s: ^Shared_Snapshot, key, handle: string) -> (m: Machine_View, ok: bool) {
	if s.cur == nil {
		return
	}
	for v in s.cur.machines {
		if removable(v) && v.handle == handle && fmt.tprintf("%s/%s", v.provider, v.id) == key {
			return v, true
		}
	}
	return
}

// removal_view asks whether to remove a machine. The caller holds s.mu.
removal_view :: proc(s: ^Shared_Snapshot, key, handle: string) -> (page: Page, ok: bool) {
	m := removable_machine(s, key, handle) or_return
	b := page_builder()
	html(&b, `<section class="card form"><h2>Remove machine {}?</h2>`, m.id)
	_, paused := s.paused[m.pool]
	switch {
	case m.state == .Warm:
		html(&b, `<p>It is a warm machine of pool {}, waiting for a job.{}</p>`, m.pool, "" if paused else " OrcJo makes a new one in its place.")
	case m.state == .Kept:
		html(&b, `<p>It is of pool {}, failed at its job, and is kept for you to look at. OrcJo removes it by itself in {}.</p>`, m.pool, short_duration(m.seconds))
	case m.waiting:
		html(&b, `<p>It is of pool {} and has not started its job yet. The job stays waiting, and OrcJo makes a new machine for it{}.</p>`, m.pool, ", but not in this pool while it is paused" if paused else "")
	case:
		html(&b, `<p class="notice warning" role="status">It has been running a job of pool {} for {}. The job is cut off, and it does not start again by itself.</p>`, m.pool, short_duration(m.seconds))
		html(&b, `<p>If you only want to stop the job, cancel it in Forgejo: OrcJo then removes the machine by itself.</p><p>`)
		if m.repo != "" {
			link(&b, fmt.tprintf("%s/%s/actions", s.forgejo_url, m.repo), fmt.tprintf("Actions of %s", m.repo))
		}
		html(&b, `</p>`)
	}
	html(&b, `<form method="post" action="/machines/remove"><input type="hidden" name="machine" value="{}"><input type="hidden" name="job" value="{}"><div class="buttons"><button class="primary">Remove it</button><a href="/machines">Keep it</a></div></form></section>`, key, handle)
	return Page{menu = .Machines, title = "Machines", fixed = `<p class="back"><a href="/machines">Machines</a></p>`, live = strings.to_string(b)}, true
}
