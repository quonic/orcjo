package orcjo

// The Configuration pages: what orcjo.ini says, a form for each section, the whole file as text,
// and earlier versions. Every change is first shown as a difference with its consequences; only
// then can it be saved, and OrcJo restarts with it. The work on the file is in config_edit.odin.

import "core:encoding/ini"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"

// Config_State is what a page needs to know about the file. web.odin fills it for each request.
Config_State :: struct {
	file:     ^Config_File,
	text:     string, // the file as it is now
	read_err: string, // why it could not be read
	m:        ini.Map, // text, parsed
}

config_state :: proc(file: ^Config_File) -> (c: Config_State) {
	c.file = file
	c.text, c.read_err = config_read(file.path)
	c.m, _ = ini.load_map_from_string(c.text, context.temp_allocator)
	return
}

@(private = "file")
BACK :: `<p class="back"><a href="/config">Configuration</a></p>`

// section_title puts a section's name into words: "Pool arch".
@(private = "file")
section_title :: proc(section: string) -> string {
	switch section {
	case "orcjo": return "General"
	case "forgejo": return "Forgejo"
	case "web": return "Web interface"
	case "notify": return "Notifications"
	case "cache": return "Job cache"
	}
	kind, _, name := strings.partition(section, ".")
	return fmt.tprintf("%s %s", kind_title(kind), name)
}

@(private = "file")
kind_title :: proc(kind: string) -> string {
	switch kind {
	case "pool": return "Pool"
	case "template": return "Template"
	}
	return "Provider"
}

// section_names returns the names after "pool." or "provider.", in the file's order.
@(private = "file")
section_names :: proc(text, prefix: string) -> []string {
	out := make([dynamic]string, 0, 8, context.temp_allocator)
	outer: for l in ini_lines(text) {
		if l.kind == .Section && strings.has_prefix(l.section, prefix) {
			name := l.section[len(prefix):]
			for o in out {
				if o == name {
					continue outer
				}
			}
			append(&out, name)
		}
	}
	return out[:]
}

// restart_note says that OrcJo is about to restart, or "". The caller holds s.mu.
restart_note :: proc(s: ^Shared_Snapshot) -> string {
	if s.restart_at == {} {
		return ""
	}
	starting := 0
	if s.cur != nil {
		for p in s.cur.pools {
			starting += p.starting
		}
	}
	if starting > 0 {
		return fmt.tprintf("OrcJo restarts when the machines it is making are done (%d now). Until then it starts no new ones. Running jobs go on.", starting)
	}
	return "OrcJo is restarting. This takes a few seconds; running jobs go on."
}

// config_view is the Configuration page.
// building is builds_notice's text.
config_view :: proc(c: Config_State, restarting, building: string, versions: []Config_Version, getenv: proc(key: string) -> string, z: Zone) -> Page {
	b := page_builder()
	page := Page{menu = .Config, title = "Configuration", path = "/config"}
	if restarting != "" {
		html(&b, `<p class="notice" role="status">{}</p>`, restarting)
	}
	html(&b, `{}`, Raw(building))
	if c.read_err != "" {
		html(&b, `<p class="notice critical" role="alert">OrcJo {}. It goes on with the configuration it started with, but could not start again.</p>`, c.read_err)
		page.live = strings.to_string(b)
		return page
	}
	_, err := config_try(c.text, getenv)
	if err != "" {
		html(&b, `<p class="notice critical" role="alert">The file has a mistake, so OrcJo could not start again: {}</p>`, err)
	} else if c.text != c.file.text && restarting == "" {
		html(&b, `<div class="notice warning" role="status"><p>The file has changes that OrcJo does not use yet. It reads the file when it starts.</p>`)
		if c.file.supervised && building == "" {
			html(&b, `<form method="post" action="/config/restart"><button>Restart OrcJo</button></form>`)
		}
		html(&b, `</div>`)
	}
	warnings(&b, c.text)
	if !c.file.editable {
		html(&b, `<p class="notice">OrcJo may not write {}, so it can only be changed on the server. OrcJo's documentation on the web interface says how to move it.</p>`, c.file.path)
	}
	action := "Edit" if c.file.editable else "Show"

	html(&b, `<section class="card"><div class="title"><h2>Pools</h2>{}</div><div class="scroll"><table><thead><tr><th>Pool</th><th>Provider</th><th>Labels</th><th>Most at once</th><th>Warm</th><th></th></tr></thead><tbody>`, Raw(`<a href="/config/add?kind=pool">Add a pool</a>`) if c.file.editable else Raw(""))
	for name in section_names(c.text, "pool.") {
		s := fmt.tprintf("pool.%s", name)
		html(&b, `<tr><td><strong>{}</strong></td><td>{}</td><td>`, name, ini_get(c.m, s, "provider", "–"))
		for l in strings.split(ini_get(c.m, s, "labels"), ",", context.temp_allocator) {
			html(&b, `<code>{}</code> `, strings.trim_space(l))
		}
		html(&b, `</td><td>{}</td><td>{}</td><td><a href="/config/edit?section={}" aria-label="{} pool {}">{}</a></td></tr>`, ini_get(c.m, s, "max", "1"), ini_get(c.m, s, "warm", "0"), url_escape_string(s), action, name, action)
	}
	html(&b, `</tbody></table></div></section><section class="card"><div class="title"><h2>Providers</h2>{}</div><div class="scroll"><table><thead><tr><th>Provider</th><th>Type</th><th>Address</th><th></th></tr></thead><tbody>`, Raw(`<a href="/config/add?kind=provider">Add a provider</a>`) if c.file.editable else Raw(""))
	for name in section_names(c.text, "provider.") {
		s := fmt.tprintf("provider.%s", name)
		html(&b, `<tr><td><strong>{}</strong></td><td>{}</td><td class="wrap">{}</td><td><a href="/config/edit?section={}" aria-label="{} provider {}">{}</a></td></tr>`, name, ini_get(c.m, s, "type"), ini_get(c.m, s, "url"), url_escape_string(s), action, name, action)
	}
	html(&b, `</tbody></table></div></section><section class="card"><div class="title"><h2>Templates OrcJo builds</h2>{}</div>`, Raw(`<a href="/config/add?kind=template">Add a template</a>`) if c.file.editable else Raw(""))
	if names := section_names(c.text, "template."); len(names) == 0 {
		html(&b, `<p class="empty">None: the templates are built with the scripts in templates/ and images/. One that OrcJo builds itself is built anew on a schedule, and from the Templates page.</p>`)
	} else {
		html(&b, `<div class="scroll"><table><thead><tr><th>Definition</th><th>System</th><th>Where</th><th>Built anew</th><th></th></tr></thead><tbody>`)
		for name in names {
			s := fmt.tprintf("template.%s", name)
			where_ := ini_get(c.m, s, "providers", "–")
			if nodes := ini_get(c.m, s, "nodes"); nodes != "" {
				where_ = fmt.tprintf("%s (nodes %s)", where_, nodes)
			}
			html(&b, `<tr><td><code>@{}</code></td><td>{}</td><td class="wrap">{}</td><td>{}</td><td><a href="/config/edit?section={}" aria-label="{} template {}">{}</a></td></tr>`, name, ini_get(c.m, s, "base", "–"), where_, ini_get(c.m, s, "rebuild", "only when asked"), url_escape_string(s), action, name, action)
		}
		html(&b, `</tbody></table></div>`)
	}
	html(&b, `</section><section class="card"><h2>OrcJo</h2><div class="scroll"><table><tbody>`)
	row :: proc(b: ^strings.Builder, section, what, action: string) {
		html(b, `<tr><td><strong>{}</strong></td><td class="wrap">{}</td><td><a href="/config/edit?section={}" aria-label="{} {}">{}</a></td></tr>`, section_title(section), what, section, action, section_title(section), action)
	}
	row(&b, "orcjo", fmt.tprintf("polls every %s s, log level %s, warm machines %s", ini_get(c.m, "orcjo", "poll_interval", "5"), ini_get(c.m, "orcjo", "log_level", "info"), ini_get(c.m, "orcjo", "warm", "on")), action)
	row(&b, "forgejo", ini_get(c.m, "forgejo", "url"), action)
	row(&b, "web", fmt.tprintf("%s, %s days of history", ini_get(c.m, "web", "url", ini_get(c.m, "web", "listen")), ini_get(c.m, "web", "history_days", "90")), action)
	row(&b, "notify", fmt.tprintf("on, format %s", ini_get(c.m, "notify", "format", "json")) if "notify" in c.m else "off", action)
	row(&b, "cache", ini_get(c.m, "cache", "url", "off"), action)
	html(&b, `<tr><td><strong>The whole file</strong></td><td class="wrap">{}</td><td><a href="/config/file" aria-label="{} the whole file">{}</a></td></tr></tbody></table></div></section>`, c.file.path, action, action)

	if len(versions) > 0 {
		html(&b, `<section class="card"><h2>Versions</h2><div class="scroll"><table><thead><tr><th>Since</th><th>By</th><th></th></tr></thead><tbody>`)
		for v, i in versions {
			html(&b, `<tr><td class="time">{}</td><td>{}</td><td>`, when_text(z, v.at), v.user if v.user != "" else "on the server")
			if i == 0 {
				html(&b, `latest`)
			} else {
				html(&b, `<a href="/config/version/{}">Compare or go back</a>`, v.id)
			}
			html(&b, `</td></tr>`)
		}
		html(&b, `</tbody></table></div></section>`)
		zone_note(&b, z)
	}
	page.live = strings.to_string(b)
	return page
}

@(private = "file")
warnings :: proc(b: ^strings.Builder, text: string) {
	list := config_warnings(text)
	if len(list) == 0 {
		return
	}
	html(b, `<div class="notice warning" role="status"><p>Perhaps a mistake in the file:</p><ul>`)
	for w in list {
		html(b, `<li>{}</li>`, w)
	}
	html(b, `</ul></div>`)
}

// ---- forms ----

// Config_Form is a form for one section, as first opened or as sent with a problem.
Config_Form :: struct {
	section: string, // "pool.arch"; for a new one, "pool.", "provider." or "template."
	adding:  bool,
	name:    string, // what was typed for a new one
	type:    string, // of a provider
	sent:    map[string]string, // the form as sent; nil to show the file's values
	problem: string,
}

@(private = "file")
FIELD_PREFIX :: "f_"

// form_fields returns the settings to show, with the choices that depend on the file.
@(private = "file")
form_fields :: proc(c: Config_State, f: Config_Form) -> (fields: []Config_Field, known: bool) {
	if f.adding && f.section == "provider." {
		t: ^Provider_Type
		if t, known = provider_type_by_name(f.type); known {
			fields = t.fields
		}
		return
	}
	if fields, known = config_fields(c.m, f.section); !known || strings.has_prefix(f.section, "provider.") {
		return
	}
	own := make([]Config_Field, len(fields), context.temp_allocator)
	copy(own, fields)
	for &field in own {
		if field.key == "base" && strings.has_prefix(f.section, "template.") {
			field.options = distro_names()
		}
		if field.key == "provider" && strings.has_prefix(f.section, "pool.") {
			field.options = section_names(c.text, "provider.")
			field.required = len(field.options) > 1
			if !field.required && len(field.options) == 1 {
				field.default = field.options[0]
			}
		}
	}
	return own, true
}

// form_view is the page with the form; ok is false if there is no such section.
form_view :: proc(c: Config_State, f: Config_Form) -> (page: Page, ok: bool) {
	b := page_builder()
	if f.adding && f.section == "provider." && f.type == "" {
		html(&b, `<section class="card form"><h2>Add a provider</h2><p>What kind?</p><ul class="choices">`)
		for t in provider_types {
			html(&b, `<li><a href="/config/add?kind=provider&amp;type={}">{}</a></li>`, t.name, t.name)
		}
		html(&b, `</ul></section>`)
		return Page{menu = .Config, title = "Configuration", fixed = BACK, live = strings.to_string(b)}, true
	}
	if !f.adding && f.section not_in c.m {
		if !section_optional(f.section) {
			return
		}
	}
	fields := form_fields(c, f) or_return
	kind, _, _ := strings.partition(f.section, ".")
	title := section_title(f.section)
	if f.adding {
		switch kind {
		case "pool": title = "Add a pool"
		case "template": title = "Add a template"
		case: title = fmt.tprintf("Add a provider of type %s", f.type)
		}
	}
	html(&b, `<section class="card form"><h2>{}</h2>`, title)
	if f.problem != "" {
		html(&b, `<p class="notice critical" role="alert">{}</p>`, f.problem)
	}
	html(&b, `<form method="post" action="/config/edit"><input type="hidden" name="section" value="{}">`, f.section)
	if f.adding {
		html(&b, `<input type="hidden" name="adding" value="1"><input type="hidden" name="type" value="{}">
<label>Name<input name="name" value="{}" required maxlength="32" pattern="[a-z0-9\-]+" autocapitalize="none" spellcheck="false" aria-describedby="h_name"><small id="h_name">a-z, 0-9 and -. It can't be changed later: {}</small></label>`, f.type, f.name, "pools name it as @name, and OrcJo finds its templates by it." if kind == "template" else "OrcJo finds its machines by it.")
	}
	for field in fields {
		value := f.sent[strings.concatenate({FIELD_PREFIX, field.key}, context.temp_allocator)] if f.sent != nil else ini_get(c.m, f.section, field.key)
		id := fmt.tprintf("f_%s", field.key)
		html(&b, `<label>{}`, field.title)
		describe := Raw("")
		if field.help != "" {
			describe = Raw(fmt.tprintf(` aria-describedby="h_%s"`, field.key)) // keys are ours
		}
		if len(field.options) > 0 {
			html(&b, `<select name="{}"{}>`, id, describe)
			if !field.required || value == "" {
				html(&b, `<option value="">{}</option>`, fmt.tprintf("%s (default)", field.default) if field.default != "" else "Choose one")
			}
			listed := value == ""
			for o in field.options {
				html(&b, `<option{}>{}</option>`, Raw(" selected") if o == value else Raw(""), o)
				listed |= o == value
			}
			if !listed {
				html(&b, `<option selected>{}</option>`, value)
			}
			html(&b, `</select>`)
		} else {
			html(&b, `<input name="{}" value="{}" placeholder="{}"{}{} autocapitalize="none" autocomplete="off" spellcheck="false">`, id, value, field.default, Raw(" required") if field.required else Raw(""), describe)
		}
		if field.help != "" {
			html(&b, `<small id="h_{}">{}</small>`, field.key, field.help)
		}
		html(&b, `</label>`)
	}
	if c.file.editable {
		html(&b, `<div class="buttons"><button class="primary">Review the change</button>`)
		if !f.adding && (kind == "pool" || kind == "provider" || kind == "template") {
			html(&b, `<button name="remove" value="1" formnovalidate>Remove this {}</button>`, kind)
		}
		if (kind == "notify" || kind == "cache") && f.section in c.m {
			html(&b, `<button name="remove" value="1" formnovalidate>Turn {} off</button>`, "notifications" if kind == "notify" else "the cache")
		}
		html(&b, `</div>`)
	}
	html(&b, `</form></section>`)
	return Page{menu = .Config, title = "Configuration", fixed = BACK, live = strings.to_string(b)}, true
}

// form_apply makes the new text from a form that was sent.
form_apply :: proc(c: Config_State, f: Config_Form) -> (text: string, problem: string) {
	section := f.section
	text = c.text
	if f.adding {
		if section != "pool." && section != "provider." && section != "template." {
			return "", "There is no such section."
		}
		if !valid_name(f.name) {
			return "", "A name may only use a-z, 0-9 and -, and at most 32 of them."
		}
		section = strings.concatenate({f.section, f.name}, context.temp_allocator)
		if section in c.m {
			return "", fmt.tprintf("There already is a %s.", strings.to_lower(section_title(section), context.temp_allocator))
		}
		if f.section == "provider." {
			text = ini_set(text, section, "type", f.type)
		}
	} else if section not_in c.m && !section_optional(section) {
		return "", "There is no such section."
	} else if f.sent["remove"] != "" {
		return ini_remove_section(text, section), ""
	}
	fields, known := form_fields(c, f)
	if !known {
		return "", "There is no such section."
	}
	for field in fields {
		sent, has := f.sent[strings.concatenate({FIELD_PREFIX, field.key}, context.temp_allocator)]
		value := strings.trim_space(sent)
		if !has || value == ini_get(c.m, section, field.key) {
			continue
		}
		if strings.contains_any(value, "\r\n\x00") {
			return "", fmt.tprintf("%s: must be one line.", field.title)
		}
		text = ini_set(text, section, field.key, value)
		// The file's format has its own idea of quotes and comments: see that it reads as meant.
		m, _ := ini.load_map_from_string(text, context.temp_allocator)
		if ini_get(m, section, field.key) != value {
			return "", fmt.tprintf("%s: the file can't hold %q. A ; or # after a space starts a comment, and quotes around a value are dropped.", field.title, value)
		}
	}
	return text, ""
}

// file_view is the page with the whole file as text.
file_view :: proc(c: Config_State, text, problem: string) -> Page {
	b := page_builder()
	html(&b, `<section class="card"><h2>{}</h2>`, c.file.path)
	if problem != "" {
		html(&b, `<p class="notice critical" role="alert">{}</p>`, problem)
	}
	html(
		&b,
		`<form method="post" action="/config/review"><textarea name="text" rows="34" spellcheck="false" autocapitalize="none" autocomplete="off" wrap="off" aria-label="The configuration file"{}>
{}</textarea>{}</form></section>`,
		Raw("") if c.file.editable else Raw(" readonly"),
		text,
		Raw(`<button class="primary">Review the change</button>`) if c.file.editable else Raw(""),
	)
	return Page{menu = .Config, title = "Configuration", fixed = BACK, live = strings.to_string(b)}
}

// ---- review ----

Config_Review :: struct {
	text:    string, // the file as it would become
	title:   string,
	problem: string, // with an earlier try to save
}

// config_consequences says what a change does beyond the file. The caller holds s.mu.
config_consequences :: proc(old, new: Config_Outline, s: ^Shared_Snapshot) -> []string {
	out := make([dynamic]string, 0, 4, context.temp_allocator)
	for name in old.providers {
		if slice.contains(new.providers, name) {
			continue
		}
		n := 0
		if s.cur != nil {
			for p in s.cur.providers {
				n += p.machines if p.name == name else 0
			}
		}
		if n > 0 {
			append(&out, fmt.tprintf("Provider %s goes. OrcJo forgets the %d machines it has there now: you would have to remove them yourself. Better wait until there are none.", name, n))
		} else {
			append(&out, fmt.tprintf("Provider %s goes. OrcJo no longer looks after machines there.", name))
		}
	}
	for name, i in old.pools {
		jobs := 0
		if s.cur != nil {
			if p := pool_view(s.cur.pools, name); p != nil {
				jobs = p.jobs + p.starting
			}
		}
		at, stays := slice.linear_search(new.pools, name)
		switch {
		case stays && new.scopes[at] == old.scopes[i]:
		case stays && jobs > 0:
			// reap looks for their runners in the pool's scope (orcjo.odin).
			append(&out, fmt.tprintf("Pool %s gets another scope, and the %d jobs it has now are cut off. Better wait until there are none.", name, jobs))
		case stays:
			append(&out, fmt.tprintf("Pool %s gets another scope. A job it gets before the restart is cut off.", name))
		case jobs > 0:
			append(&out, fmt.tprintf("Pool %s goes, and the %d jobs it has now are cut off. Better wait until there are none.", name, jobs))
		case:
			append(&out, fmt.tprintf("Pool %s goes. A job it gets before the restart is cut off.", name))
		}
	}
	for name in old.definitions {
		if !slice.contains(new.definitions, name) {
			append(&out, fmt.tprintf("OrcJo no longer builds template %s. The templates it has built stay, and pools that name @%s go on with the newest; OrcJo neither replaces nor removes them.", name, name))
		}
	}
	for name, i in new.definitions {
		if slice.contains(old.definitions, name) {
			continue
		}
		when_ := "right after the restart wherever it has none, and from then on by its schedule" if new.scheduled[i] else "when someone asks for it on the Templates page"
		append(&out, fmt.tprintf("OrcJo builds template %s %s. Templates that are there and tagged for @%s count as its earlier builds: on each node the newest stays, with %d before it, and OrcJo removes the others once no pool uses them and no machine is made from them.", name, when_, name, new.keep[i]))
	}
	switch {
	case !new.web.enabled:
		append(&out, "This turns the web interface off. Only someone on the server can turn it on again.")
	case new.web.listen != old.web.listen || new.web.url != old.web.url:
		append(&out, "This changes where the web interface is. If you can't reach it afterwards, someone must put the file back on the server: the one before is next to it, with .old after its name.")
	}
	if new.web.enabled && new.web.data_dir != old.web.data_dir {
		append(&out, "This changes the data directory: accounts and history stay in the old one.")
	}
	return out[:]
}

// review_view shows what a change does to the file, with the button that saves it.
review_view :: proc(c: Config_State, r: Config_Review, s: ^Shared_Snapshot, getenv: proc(key: string) -> string) -> Page {
	b := page_builder()
	html(&b, `<section class="card"><h2>{}</h2>`, r.title)
	if r.problem != "" {
		html(&b, `<p class="notice critical" role="alert">{}</p>`, r.problem)
	}
	outline, err := config_try(r.text, getenv)
	switch {
	case r.text == c.text:
		html(&b, `<p class="empty">This changes nothing.</p></section>`)
		return Page{menu = .Config, title = "Configuration", fixed = BACK, live = strings.to_string(b)}
	case err != "":
		html(&b, `<p class="notice critical" role="alert">OrcJo could not start with this: {}</p>`, err)
	case:
		old, _ := config_try(c.text, getenv)
		for text in config_consequences(old, outline, s) {
			html(&b, `<p class="notice warning" role="status">{}</p>`, text)
		}
	}
	warnings(&b, r.text)
	render_diff(&b, diff_lines(c.text, r.text))
	building := builds_active(s) > 0
	if building {
		builds_notice(&b, s)
	}
	if err == "" && c.file.editable && !building {
		html(&b, `<form method="post" action="/config/save"><input type="hidden" name="base" value="{}"><textarea name="text" hidden>
{}</textarea>`, text_id(c.text), r.text)
		if config_needs_password(c.text, r.text) {
			html(&b, `<label class="short">Your password<input type="password" name="password" autocomplete="current-password" required><small>This changes more than pools: it can decide where OrcJo sends its tokens.</small></label>`)
		}
		if c.file.supervised {
			html(&b, `<p class="foot">OrcJo finishes the machines it is making, then restarts. Running jobs go on.</p>`)
		} else {
			html(&b, `<p class="foot">Nothing starts OrcJo again when it ends (it does not run under systemd), so restart it yourself afterwards.</p>`)
		}
		html(&b, `<div class="buttons"><button class="primary">{}</button><a href="/config">Cancel</a></div></form>`, "Save and restart OrcJo" if c.file.supervised else "Save")
	}
	html(&b, `</section>`)
	return Page{menu = .Config, title = "Configuration", fixed = BACK, live = strings.to_string(b)}
}

// render_diff shows the changed lines with a few around them.
@(private = "file")
render_diff :: proc(b: ^strings.Builder, lines: []Diff_Line) {
	CONTEXT :: 3
	near := make([]bool, len(lines), context.temp_allocator)
	for l, i in lines {
		if l.kind != .Same {
			for n in max(i - CONTEXT, 0) ..< min(i + CONTEXT + 1, len(lines)) {
				near[n] = true
			}
		}
	}
	html(b, `<div class="scroll diff" role="group" aria-label="What changes in the file" tabindex="0">`)
	section := "" // the one the next lines shown are in
	for l, i in lines {
		is_section := strings.has_prefix(strings.trim_space(l.text), "[")
		if !near[i] {
			if is_section {
				section = l.text
			}
			if i + 1 == len(lines) || near[i + 1] {
				// Name the section, unless its header comes before the first change anyway.
				name := section if i + 1 < len(lines) else ""
				for next in lines[i + 1:] {
					if strings.has_prefix(strings.trim_space(next.text), "[") {
						name = ""
					}
					if next.kind != .Same || name == "" {
						break
					}
				}
				html(b, `<div class="gap">… {}</div>`, name)
			}
			continue
		}
		if is_section && l.kind != .Removed {
			section = l.text
		}
		switch l.kind {
		case .Same: html(b, `<div><span>&nbsp;</span>{}</div>`, l.text)
		case .Removed: html(b, `<del><span>−</span>{}</del>`, l.text)
		case .Added: html(b, `<ins><span>+</span>{}</ins>`, l.text)
		}
	}
	html(b, `</div>`)
}

// version_title names an earlier version on its page.
version_title :: proc(v: Config_Version, z: Zone) -> string {
	return fmt.tprintf("Go back to the version of %s", when_text(z, v.at))
}

// restart_request asks the main loop to restart OrcJo.
restart_request :: proc(s: ^Shared_Snapshot) {
	if s.restart_at == {} {
		s.restart_at = time.now()
	}
}
