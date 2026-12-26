package orcjo

// Changing orcjo.ini from the web interface. The file stays the only place the configuration is in,
// and stays a person's file: an edit touches the lines it has to and leaves comments, order and
// spacing alone. What config_load doesn't know it ignores, so config_warnings looks for mistakes
// that would otherwise go unseen.

import "core:crypto/hash"
import "core:encoding/hex"
import "core:encoding/ini"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"

CONFIG_MAX :: 128 * 1024 // bytes
EXIT_RESTART :: 75 // the exit code that asks systemd for a restart (deploy/orcjo.service)

// Config_File is where the configuration came from.
Config_File :: struct {
	path:       string, // absolute or relative to the working directory, which does not change
	text:       string, // as it was at the start
	editable:   bool, // OrcJo can write it
	supervised: bool, // something starts OrcJo again when it ends
}

// Config_Field describes one setting, for the forms and for config_warnings.
Config_Field :: struct {
	key, title, help: string,
	default:          string, // shown as such; config_load has the real one
	options:          []string, // the only values allowed, if any
	required:         bool,
}

orcjo_fields := []Config_Field {
	{key = "poll_interval", title = "Seconds between polls", default = "5", help = "How often OrcJo looks for waiting jobs and finished machines."},
	{key = "log_level", title = "Log level", default = "info", options = {"debug", "info", "warning", "error"}},
	{key = "warm", title = "Warm machines", default = "on", options = {"on", "off"}, help = "Off turns them off in every pool, whatever the pools say."},
}

forgejo_fields := []Config_Field {
	{key = "url", title = "Address", required = true, help = "Such as https://git.example.com/"},
	{key = "token_env", title = "Token: environment variable", help = "The name of the variable that holds it, never the token itself. The token needs write:admin, and read:repository for the results of jobs."},
	{key = "token_file", title = "Token: file", help = "Or the path of a file on the server that holds it."},
}

web_fields := []Config_Field {
	{key = "listen", title = "Listen on", required = true, help = "ADDRESS:PORT on the server. It has no TLS: keep it local, behind a reverse proxy."},
	{key = "url", title = "Address in the browser", help = "Such as https://orcjo.example.com/"},
	{key = "data_dir", title = "Data directory", help = "Where the accounts and the history are. The systemd unit sets it."},
	{key = "history_days", title = "Days of history", default = "90"},
	{key = "metrics_token_env", title = "Metrics token: environment variable", help = "The name of the variable that holds it. Prometheus sends this token to read /metrics."},
	{key = "metrics_token_file", title = "Metrics token: file", help = "Or the path of a file on the server that holds it."},
	{key = "forgejo_client_id", title = "Sign in with Forgejo: client ID", help = "Of the OAuth2 application that OrcJo is in Forgejo. Its redirect URI is the address in the browser with /login/forgejo/callback after it."},
	{key = "forgejo_client_secret_env", title = "Client secret: environment variable", help = "The name of the variable that holds it, never the secret itself."},
	{key = "forgejo_client_secret_file", title = "Client secret: file", help = "Or the path of a file on the server that holds it."},
	{key = "forgejo_admins", title = "Administrators from Forgejo", help = "Users, organizations, or teams as ORG:TEAM, with commas between. They can change everything in OrcJo."},
	{key = "forgejo_viewers", title = "Viewers from Forgejo", help = "The same for those who may only look. * is everyone with an account in Forgejo."},
}

notify_fields := []Config_Field {
	{key = "url_env", title = "Address: environment variable", help = "The name of the variable that holds the address to send to, never the address itself: who has it can send messages there."},
	{key = "url_file", title = "Address: file", help = "Or the path of a file on the server that holds it."},
	{key = "format", title = "Format", default = "json", options = {"json", "ntfy", "slack", "discord"}, help = "What the receiver understands. slack also suits Mattermost, Rocket.Chat and Matrix (hookshot)."},
	{key = "token_env", title = "Token: environment variable", help = "The name of the variable that holds a token for the receiver, if it wants one."},
	{key = "token_file", title = "Token: file", help = "Or the path of a file on the server that holds it."},
	{key = "delay", title = "Delay", default = "120", help = "Seconds a problem must be there before a message says so, and be gone before one says that it is over."},
	{key = "job_waits", title = "Longest wait", default = "3600", help = "Seconds a job may wait for a machine before a message says so. 0: any time."},
}

cache_fields := []Config_Field {
	{key = "url", title = "Address", required = true, help = "Of the cache server, as the job machines reach it. Such as http://cache.example.com:8090"},
	{key = "key_env", title = "Key: environment variable", help = "The name of the variable that holds the key OrcJo shares with the cache server, never the key itself."},
	{key = "key_file", title = "Key: file", help = "Or the path of a file on the server that holds it."},
}

pool_fields := []Config_Field {
	{key = "provider", title = "Provider", help = "Where its machines run."},
	{key = "os", title = "System", default = "linux", options = {"linux", "windows"}},
	{key = "labels", title = "Labels", required = true, help = "With commas between. The pool runs a job if these include every label in the job's runs-on."},
	{key = "templates", title = "Templates", required = true, help = "What machines are made from, with commas between. @name: the newest template built for that definition, on every node (Proxmox: node:@name for one node). Or fixed ones. Proxmox: node:vmid, one per node. libvirt: the name of a domain. Podman: an image."},
	{key = "max", title = "Most machines at once", default = "1"},
	{key = "repo_max", title = "Most machines for one repository", default = "0", help = "So that one repository can't fill the pool: its other jobs wait, and later jobs of other repositories pass them. 0: no limit."},
	{key = "priority", title = "Priority", default = "0", help = "If several pools can run a job, the one with the highest number (0 or more) is tried first, then by name."},
	{key = "warm", title = "Warm machines", default = "0", help = "Kept booted and waiting for a job. They count against the most at once."},
	{key = "warm_hours", title = "Warm hours", help = "When it keeps them, by the server's clock, such as Mon-Fri 08:00-18:00, Sat 10:00-14:00. Outside these hours it keeps none. Empty: always."},
	{key = "scope", title = "Scope", default = "global", help = "Whose jobs: global, org:NAME, repo:OWNER/NAME or user."},
	{key = "repos", title = "Only these repositories", help = "Such as acme/app, me/*. Empty: all in the scope. Podman pools with global scope need it."},
	{key = "boot_timeout", title = "Boot timeout", default = "300", help = "Seconds a new machine may take to answer."},
	{key = "assign_timeout", title = "Pick-up timeout", default = "600", help = "Seconds the runner may take to pick up its job."},
	{key = "max_lifetime", title = "Longest job", default = "10800", help = "Seconds after which a machine is removed, whatever it is doing."},
	{key = "warm_max_age", title = "Warm machine age", default = "3600", help = "Seconds before an unused warm machine is replaced."},
	{key = "keep_failed", title = "Keep a failed machine", default = "0", help = "Seconds a machine that failed at its job stays, for you to look at; 0: not at all. One at a time, never past the longest job. It takes one of the places, so the most at once must be 2 or more. Not on Podman."},
}

// base's choices are the distros OrcJo can build (form_fields).
template_fields := []Config_Field {
	{key = "base", title = "System", required = true, help = "What the template is made of: the distro's cloud image, or on Podman its container image, with what a runner needs on top. For windows-2025, the Windows ISO you put on the storage, installed and set up by OrcJo."},
	{key = "providers", title = "Providers", required = true, help = "Where it is built, with commas between: a template on each."},
	{key = "nodes", title = "Nodes", help = "Proxmox: the nodes to build it on, with commas between. Each gets a template of its own."},
	{key = "rebuild", title = "Build anew", help = "How often: 7d or 12h after the last build, or at a time by the server's clock, such as Sun 03:00 or 03:00 for every day. Empty: only when someone asks."},
	{key = "keep", title = "Old templates kept", default = "1", help = "How many of the templates a newer one has replaced stay, on each node, to go back to. The others are removed once no machine is made from them."},
	{key = "test", title = "Test", default = "on", options = {"on", "off"}, help = "Make a machine from a new template, and only use the template if that machine gets ready for a job. off: use it untested."},
	{key = "storage", title = "Storage", default = "local-zfs", help = "Proxmox: where the template's disk goes."},
	{key = "net", title = "Network", default = "bridge=vmbr0", help = "Proxmox: the network of the build machine, and so of the job machines. Such as bridge=vmbr0,tag=20."},
	{key = "vga", title = "Display", help = "Proxmox: serial0 for a serial console (the default for Linux), or std (the default for Windows)."},
	{key = "iso", title = "Windows ISO", help = "Windows: the file name of the installation ISO. On Proxmox it is on the provider's build storage of each node; on libvirt it is in the provider's storage pool. Empty: orcjo-windows-server-2025-eval.iso."},
	{key = "updates", title = "Windows updates", help = "Windows: on (the default) installs what Windows Update offers before the template is made, which can take an hour or more. off leaves Windows as the ISO has it."},
	{key = "tools", title = "Tools", help = "Windows: what the template gets besides Git, Node.js and the runner, with commas between. Lists that OrcJo has: dotnet, go, java, msvc, odin, python, rust. Or the path, on OrcJo's server, of a list of your own, which can name winget packages, URLs and GitHub releases."},
	{key = "provision", title = "Own setup script", help = "Windows: the path, on OrcJo's server, of a PowerShell script of yours, for what a list of tools can't do. It runs in the build machine as SYSTEM, after the tools are installed."},
}

// For providers that reach a socket with host_socket_open.
SSH_CONFIG_FIELD :: Config_Field{key = "ssh_config", title = "SSH configuration", help = "The path of an ssh_config on the server that defines the host in the address. Only for ssh:// addresses."}

// For every type of provider: config_load reads it.
MAX_MEMORY_FIELD :: Config_Field{key = "max_memory", title = "Most memory", help = "What OrcJo's machines may use together, such as 48g, over all pools; with several nodes, on each of them. What does not fit waits or goes to another pool. Empty: no limit."}

// config_fields returns the settings a section may have, besides a provider's type.
config_fields :: proc(m: ini.Map, section: string) -> (fields: []Config_Field, known: bool) {
	switch section {
	case "orcjo": return orcjo_fields, true
	case "forgejo": return forgejo_fields, true
	case "web": return web_fields, true
	case "notify": return notify_fields, true
	case "cache": return cache_fields, true
	}
	if strings.has_prefix(section, "pool.") {
		return pool_fields, true
	}
	if strings.has_prefix(section, "template.") {
		return template_fields, true
	}
	if strings.has_prefix(section, "provider.") {
		if t, ok := provider_type_by_name(ini_get(m, section, "type")); ok {
			return t.fields, true
		}
	}
	return nil, false
}

// section_optional: a section without a name of its own that may be left out, for what it sets to be
// off or at its default.
section_optional :: proc(section: string) -> bool {
	return section == "orcjo" || section == "notify" || section == "cache"
}

// ---- the file's lines ----

Ini_Line_Kind :: enum {
	Blank,
	Comment,
	Section,
	Pair,
	Other, // has no effect
}

// Ini_Line is a line as core:encoding/ini reads it.
Ini_Line :: struct {
	text:     string,
	kind:     Ini_Line_Kind,
	section:  string, // the one it is in, or starts
	key:      string,
	value_at: int, // where in text the value starts, just after the =
}

ini_lines :: proc(text: string) -> []Ini_Line {
	out := make([dynamic]Ini_Line, 0, 64, context.temp_allocator)
	rest := strings.trim_suffix(text, "\n")
	section := ""
	for line in strings.split(rest, "\n", context.temp_allocator) {
		l := Ini_Line{text = line, section = section}
		t := strings.trim_space(line)
		switch {
		case t == "":
			l.kind = .Blank
		case t[0] == '[':
			l.kind = .Section
			end := strings.index_byte(t, ']')
			section = strings.trim_space(t[1:end if end >= 0 else len(t)])
			l.section = section
		case t[0] == ';' || t[0] == '#':
			l.kind = .Comment // the parser takes "# a = b" for a setting called "# a", which nothing reads
		case:
			l.kind = .Other
			equal := strings.index(line, " =") + 1
			if equal == 0 {
				equal = strings.index_byte(line, '=')
			}
			if equal > 0 {
				l.kind = .Pair
				l.key = strings.trim_space(line[:equal])
				l.value_at = equal + 1
			}
		}
		append(&out, l)
	}
	return out[:]
}

// comment_at returns where in a pair's line its trailing comment starts, or -1 (see strip_comment).
@(private = "file")
comment_at :: proc(l: Ini_Line) -> int {
	raw := l.text[l.value_at:]
	start := len(raw) - len(strings.trim_left_space(raw))
	for i in start + 1 ..< len(raw) {
		if (raw[i] == ';' || raw[i] == '#') && (raw[i - 1] == ' ' || raw[i - 1] == '\t') {
			return l.value_at + i
		}
	}
	return -1
}

@(private = "file")
join_lines :: proc(lines: []string) -> string {
	return strings.concatenate({strings.join(lines, "\n", context.temp_allocator), "\n"}, context.temp_allocator)
}

// ini_set changes one setting. An empty value takes the setting out, so its default applies.
ini_set :: proc(text, section, key, value: string) -> string {
	lines := ini_lines(text)
	found, last := -1, -1 // the line that counts now, and the section's last setting (or its header)
	for l, i in lines {
		if l.section != section {
			continue
		}
		if l.kind == .Section || l.kind == .Pair {
			last = i
		}
		if l.kind == .Pair && l.key == key {
			found = i
		}
	}
	out := make([dynamic]string, 0, len(lines) + 3, context.temp_allocator)
	new_line := fmt.tprintf("%s = %s", key, value)
	for l, i in lines {
		switch {
		case value == "" && l.kind == .Pair && l.section == section && l.key == key:
			continue
		case value != "" && i == found:
			line := fmt.tprintf("%s %s", l.text[:l.value_at], value)
			if c := comment_at(l); c >= 0 {
				// Keep the comment in its column if there is room.
				pad := max(c - len(line), 1)
				line = strings.concatenate({line, strings.repeat(" ", pad, context.temp_allocator), l.text[c:]}, context.temp_allocator)
			}
			append(&out, line)
			continue
		}
		append(&out, l.text)
		if value != "" && found < 0 && i == last {
			append(&out, new_line)
		}
	}
	if value != "" && last < 0 {
		for len(out) > 0 && strings.trim_space(out[len(out) - 1]) == "" {
			pop(&out)
		}
		if len(out) > 0 {
			append(&out, "")
		}
		append(&out, fmt.tprintf("[%s]", section), new_line)
	}
	return join_lines(out[:])
}

// ini_remove_section takes out a section with the comments right above it. Comments right above
// the next section stay: they are that one's.
ini_remove_section :: proc(text, section: string) -> string {
	lines := ini_lines(text)
	gone := make([]bool, len(lines), context.temp_allocator)
	for l, i in lines {
		if l.kind != .Section || l.section != section {
			continue
		}
		from := i
		for from > 0 && lines[from - 1].kind == .Comment {
			from -= 1
		}
		to := i + 1
		for to < len(lines) && lines[to].kind != .Section {
			to += 1
		}
		if to < len(lines) {
			for to > i + 1 && lines[to - 1].kind == .Comment {
				to -= 1
			}
		}
		for n in from ..< to {
			gone[n] = true
		}
	}
	out := make([dynamic]string, 0, len(lines), context.temp_allocator)
	for l, i in lines {
		if !gone[i] {
			append(&out, l.text)
		}
	}
	return join_lines(out[:])
}

// config_warnings lists what is in the file but has no effect, or not the one it seems to have.
config_warnings :: proc(text: string) -> []string {
	out := make([dynamic]string, 0, 4, context.temp_allocator)
	m, _ := ini.load_map_from_string(text, context.temp_allocator)
	set := make(map[string]int, 64, context.temp_allocator) // "section\nkey" -> line
	for l, i in ini_lines(text) {
		line := i + 1
		#partial switch l.kind {
		case .Section:
			_, known := config_fields(m, l.section)
			if !known && !strings.has_prefix(l.section, "provider.") { // a provider without a good type is an error
				append(&out, fmt.tprintf("line %d: OrcJo knows no section [%s]", line, l.section))
			}
		case .Pair:
			id := fmt.tprintf("%s\n%s", l.section, l.key)
			if l.section == "" {
				append(&out, fmt.tprintf("line %d: %s is above the first [section], so it has no effect", line, l.key))
			} else if fields, known := config_fields(m, l.section); known {
				ok := l.key == "type" && strings.has_prefix(l.section, "provider.")
				for f in fields {
					ok |= f.key == l.key
				}
				if !ok {
					append(&out, fmt.tprintf("line %d: [%s] has no setting %s, so it has no effect", line, l.section, l.key))
				} else if first, twice := set[id]; twice {
					append(&out, fmt.tprintf("line %d: [%s] already has %s in line %d; this one counts", line, l.section, l.key, first))
				}
			}
			set[id] = line
		case .Other:
			append(&out, fmt.tprintf("line %d: not a setting, a [section] or a comment (; text), so it has no effect", line))
		}
	}
	return out[:]
}

// ---- checking a new version ----

Config_Outline :: struct {
	pools, providers: []string, // names
	scopes:           []string, // of the pools
	definitions:      []string, // names
	scheduled:        []bool, // of the definitions: whether OrcJo builds it by itself
	keep:             []int, // of the definitions
	web:              Web_Config, // without its secret
}

// config_try loads a configuration only to see whether it is good. Everything it returns is
// temp-allocated.
config_try :: proc(text: string, getenv: proc(key: string) -> string) -> (o: Config_Outline, err: string) {
	arena: virtual.Arena
	defer virtual.arena_destroy(&arena)
	cfg: Config
	cfg, err = config_load(text, getenv, virtual.arena_allocator(&arena))
	if err != "" {
		return {}, strings.clone(strings.trim_prefix(err, "config: "), context.temp_allocator)
	}
	o.pools = make([]string, len(cfg.pools), context.temp_allocator)
	o.scopes = make([]string, len(cfg.pools), context.temp_allocator)
	for p, i in cfg.pools {
		o.pools[i] = strings.clone(p.name, context.temp_allocator)
		o.scopes[i] = strings.clone(p.scope, context.temp_allocator)
	}
	o.providers = make([]string, len(cfg.providers), context.temp_allocator)
	for p, i in cfg.providers {
		o.providers[i] = strings.clone(p.name, context.temp_allocator)
	}
	o.definitions = make([]string, len(cfg.definitions), context.temp_allocator)
	o.scheduled = make([]bool, len(cfg.definitions), context.temp_allocator)
	o.keep = make([]int, len(cfg.definitions), context.temp_allocator)
	for def, i in cfg.definitions {
		o.definitions[i] = strings.clone(def.name, context.temp_allocator)
		o.scheduled[i] = def.rebuild != {}
		o.keep[i] = def.keep
	}
	o.web = cfg.web
	o.web.metrics_token = ""
	o.web.login = {}
	o.web.url = strings.clone(cfg.web.url, context.temp_allocator)
	o.web.data_dir = strings.clone(cfg.web.data_dir, context.temp_allocator)
	return
}

// config_needs_password: whether a change goes beyond pools and [orcjo]. The other sections say
// where OrcJo sends its tokens and which files and hosts it uses, so a session alone, which
// someone may have walked up to, is not enough.
config_needs_password :: proc(old, new: string) -> bool {
	settings :: proc(text: string) -> []string {
		m, _ := ini.load_map_from_string(text, context.temp_allocator)
		out := make([dynamic]string, 0, 32, context.temp_allocator)
		for section, pairs in m {
			if section == "orcjo" || strings.has_prefix(section, "pool.") {
				continue
			}
			for key in pairs {
				append(&out, fmt.tprintf("%s\n%s\n%s", section, key, ini_get(m, section, key)))
			}
		}
		slice.sort(out[:])
		return out[:]
	}
	return !slice.equal(settings(old), settings(new))
}

// ---- the file itself ----

// normal_text: lines end with \n, the last one too. Browsers send \r\n.
normal_text :: proc(text: string) -> string {
	t, _ := strings.replace_all(text, "\r\n", "\n", context.temp_allocator)
	return strings.concatenate({strings.trim_right(t, "\n"), "\n"}, context.temp_allocator)
}

config_read :: proc(path: string) -> (text: string, err: string) {
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil {
		return "", fmt.tprintf("cannot read %s: %v", path, rerr)
	}
	return normal_text(string(data)), ""
}

// text_id names a text, to notice that the file changed under an edit.
text_id :: proc(text: string) -> string {
	digest: [32]u8
	hash.hash_string_to_buffer(.SHA256, text, digest[:])
	id, _ := hex.encode(digest[:], context.temp_allocator)
	return string(id)
}

// config_editable tries whether OrcJo can write next to the file, which is how it replaces it.
config_editable :: proc(path: string) -> bool {
	probe := fmt.tprintf("%s.new", path)
	f, err := os.open(probe, {.Write, .Create}, {.Read_User, .Write_User})
	if err != nil {
		return false
	}
	os.close(f)
	return os.remove(probe) == nil
}

// config_save replaces the file and keeps the one before as <path>.old. At any moment, even in a
// power cut, the file is either the old or the new one.
config_save :: proc(path, old, new: string) -> (err: string) {
	if err = replace_file(fmt.tprintf("%s.old", path), old); err != "" {
		return
	}
	return replace_file(path, new)
}

@(private = "file")
replace_file :: proc(path, text: string) -> (err: string) {
	temp := fmt.tprintf("%s.new", path)
	f, oerr := os.open(temp, {.Write, .Create, .Trunc}, {.Read_User, .Write_User, .Read_Group, .Read_Other})
	if oerr != nil {
		return fmt.tprintf("cannot write %s: %v", temp, oerr)
	}
	_, werr := os.write_string(f, text)
	if werr == nil {
		werr = os.sync(f)
	}
	os.close(f)
	if werr == nil {
		werr = os.rename(temp, path)
	}
	if werr != nil {
		os.remove(temp)
		return fmt.tprintf("cannot write %s: %v", path, werr)
	}
	return ""
}

// ---- earlier versions, in the web interface's database ----

VERSIONS_KEPT :: 100

Config_Version :: struct {
	id, at: i64,
	user:   string, // "" for a change made on the server
	text:   string,
}

// config_note_version remembers a text, unless it is the latest already.
config_note_version :: proc(db: Db, text, user: string, now: i64) -> (err: string) {
	if _, err = db_run(
		db,
		"INSERT INTO config_versions (at, user, text) SELECT ?1, ?2, ?3 WHERE ?3 IS NOT (SELECT text FROM config_versions ORDER BY id DESC LIMIT 1)",
		now, user, text,
	); err != "" {
		return
	}
	_, err = db_run(db, "DELETE FROM config_versions WHERE id NOT IN (SELECT id FROM config_versions ORDER BY id DESC LIMIT ?)", i64(VERSIONS_KEPT))
	return
}

config_versions :: proc(db: Db, limit: int) -> (list: []Config_Version, err: string) {
	out := make([dynamic]Config_Version, 0, limit, context.temp_allocator)
	rows: Db_Rows
	if rows, err = db_query(db, "SELECT id, at, user FROM config_versions ORDER BY id DESC LIMIT ?", i64(limit)); err != "" {
		return
	}
	defer db_done(&rows)
	for {
		found: bool
		if found, err = db_next(&rows); err != "" || !found {
			return out[:], err
		}
		append(&out, Config_Version{id = db_col_int(rows, 0), at = db_col_int(rows, 1), user = db_col_text(rows, 2)})
	}
}

config_version :: proc(db: Db, id: i64) -> (v: Config_Version, found: bool, err: string) {
	rows: Db_Rows
	if rows, err = db_query(db, "SELECT id, at, user, text FROM config_versions WHERE id = ?", id); err != "" {
		return
	}
	defer db_done(&rows)
	if found, err = db_next(&rows); found {
		v = Config_Version{id = db_col_int(rows, 0), at = db_col_int(rows, 1), user = db_col_text(rows, 2), text = db_col_text(rows, 3)}
	}
	return
}

// ---- comparing two texts ----

Diff_Kind :: enum {
	Same,
	Removed,
	Added,
}

Diff_Line :: struct {
	kind: Diff_Kind,
	text: string,
}

// diff_lines lists the lines of both texts, with as few removed and added as possible.
diff_lines :: proc(old, new: string) -> []Diff_Line {
	a := strings.split(strings.trim_suffix(old, "\n"), "\n", context.temp_allocator)
	b := strings.split(strings.trim_suffix(new, "\n"), "\n", context.temp_allocator)
	out := make([dynamic]Diff_Line, 0, len(a) + 8, context.temp_allocator)
	start := 0
	for start < min(len(a), len(b)) && a[start] == b[start] {
		append(&out, Diff_Line{.Same, a[start]})
		start += 1
	}
	end := 0
	for end < min(len(a), len(b)) - start && a[len(a) - 1 - end] == b[len(b) - 1 - end] {
		end += 1
	}
	x, y := a[start:len(a) - end], b[start:len(b) - end]
	// common[i][j]: how many lines x[i:] and y[j:] can share, in order. For two texts with
	// nothing much in common that table would be huge, and the answer no use.
	if len(x) * len(y) <= 4_000_000 {
		w := len(y) + 1
		common := make([]i32, (len(x) + 1) * w, context.temp_allocator)
		#reverse for line, i in x {
			#reverse for other, j in y {
				common[i * w + j] = common[(i + 1) * w + j + 1] + 1 if line == other else max(common[(i + 1) * w + j], common[i * w + j + 1])
			}
		}
		i, j := 0, 0
		for i < len(x) && j < len(y) {
			switch {
			case x[i] == y[j]:
				append(&out, Diff_Line{.Same, x[i]})
				i += 1
				j += 1
			case common[(i + 1) * w + j] >= common[i * w + j + 1]:
				append(&out, Diff_Line{.Removed, x[i]})
				i += 1
			case:
				append(&out, Diff_Line{.Added, y[j]})
				j += 1
			}
		}
		x, y = x[i:], y[j:]
	}
	for l in x {
		append(&out, Diff_Line{.Removed, l})
	}
	for l in y {
		append(&out, Diff_Line{.Added, l})
	}
	for l in a[len(a) - end:] {
		append(&out, Diff_Line{.Same, l})
	}
	return out[:]
}
