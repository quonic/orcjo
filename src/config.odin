package orcjo

// Configuration: an INI file for structure, environment variables for secrets.
// See orcjo.example.ini.

import "core:encoding/ini"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

Os_Kind :: enum {
	Linux,
	Windows,
}

Pool :: struct {
	name:           string, // [a-z0-9-], also used in VM tags
	provider:       int, // index in Config.providers
	labels:         []string, // runner label names this pool serves (runs-on)
	os:             Os_Kind,
	scope:          string, // Forgejo API scope prefix: admin | orgs/X | repos/X/Y | user
	repos:          []string, // only jobs of these repositories (owner/name or owner/*); empty: any in scope
	templates:      []Template, // named by id, in the provider's syntax (Proxmox: one per node, node:vmid)
	named:          []Template_Ref, // definitions (@name): the newest template built for each, see pool_templates
	priority:       int, // of the pools that can run a job, the ones with the highest are tried first
	max:            int, // concurrent VMs
	repo_max:       int, // concurrent job VMs of one repository (0 = no limit of its own)
	boot_timeout:   int, // seconds until the guest agent must answer
	assign_timeout: int, // seconds a VM may wait without its runner becoming active
	max_lifetime:   int, // seconds before a job VM is killed regardless
	warm:           int, // VMs kept cloned, booted and waiting for a job (0 = none); counts against max
	warm_hours:     []Warm_Hours, // when it keeps them (empty: always)
	warm_max_age:   int, // seconds before a warm VM is replaced
	keep_failed:    int, // seconds to keep a VM that failed at its job (0 = not at all), one at a time; counts against max
}

// Definition is a [template.NAME] section: a template OrcJo builds itself. NAME is what pools
// name (`templates = @NAME`) and what the templates are tagged with.
Definition :: struct {
	name:      string,
	base:      ^Distro,
	providers: []int, // indexes in Config.providers: one template on each, and on each of nodes
	nodes:     []string, // for providers with nodes: where its templates are built
	net:       string, // Proxmox: the network of the build VM, and so of the job VMs
	storage:   string, // Proxmox: where the template's disk goes
	vga:       string, // Proxmox: the display
	iso:       string, // Windows: the file name of the installation ISO on the provider
	updates:   bool, // Windows: install Windows' updates in the build
	test:      bool, // make a machine from a new template before pools use it (template_trial.odin)
	tools:     []string, // Windows: tool lists, by name or by their path on OrcJo's host (windows_tools.odin)
	provision: string, // Windows: a script of the site's own, on OrcJo's host, run after the tool lists ("" = none)
	rebuild:   Rebuild,
	keep:      int, // templates a newer one has replaced that stay, on each provider and node
}

// plain_file_name: a file's name that needs no quoting anywhere, and names no directory.
plain_file_name :: proc(s: string) -> bool {
	for ch in s {
		switch ch {
		case 'A' ..= 'Z', 'a' ..= 'z', '0' ..= '9', '_', '.', '-':
		case:
			return false
		}
	}
	return s != "" && s[0] != '.' && s[0] != '-'
}

// Rebuild says when a definition's templates are built anew: every so often, or at a time of day
// (of one day of the week, or every day). The zero value: only when someone asks.
Rebuild :: struct {
	every:    i64, // seconds
	by_clock: bool,
	day:      int, // 0 = Sunday; -1 = every day
	minute:   int, // of the day, by the server's clock
}

Config :: struct {
	poll_interval:  int, // seconds
	log_level:      string,
	forgejo_url:    string,
	forgejo_token:  string,
	providers:      []Provider, // sorted by name
	warm:           bool, // [orcjo] warm = on|off; off sets every pool's warm to 0
	pools:          []Pool, // by priority, then name
	definitions:    []Definition, // sorted by name
	web:            Web_Config,
	notify:         Notify_Config,
	cache:          Cache_Config,
}

// Web_Config: the [web] section. Without `listen` there is no web interface.
Web_Config :: struct {
	enabled:       bool,
	listen:        net.Endpoint,
	url:           string, // what people open in the browser; https there makes the session cookie https-only
	data_dir:      string, // where the database is
	history_days:  int, // how long the history of a job is kept
	metrics_token: string, // what a monitoring system sends to read /metrics; "" for none
	login:         Forgejo_Login, // signing in with Forgejo
}

// config_load parses the INI text. Secrets are looked up with getenv (injectable for tests).
config_load :: proc(src: string, getenv: proc(key: string) -> string, allocator := context.allocator) -> (cfg: Config, err: string) {
	context.allocator = allocator
	m, aerr := ini.load_map_from_string(src, allocator)
	if aerr != nil {
		return {}, "config: out of memory"
	}

	get :: ini_get
	get_int :: ini_get_int
	secret :: ini_secret

	e: string
	if cfg.poll_interval, e = get_int(m, "orcjo", "poll_interval", 5); e != "" {return {}, e}
	cfg.log_level = strings.clone(get(m, "orcjo", "log_level", "info"))
	switch get(m, "orcjo", "warm", "on") {
	case "on", "true", "yes", "1":
		cfg.warm = true
	case "off", "false", "no", "0":
		cfg.warm = false
	case:
		return {}, "config: [orcjo] warm must be on or off"
	}

	cfg.forgejo_url = strings.clone(get(m, "forgejo", "url"))
	if cfg.forgejo_url == "" {return {}, "config: [forgejo] url is required"}
	if cfg.forgejo_token, e = secret(m, "forgejo", "token", getenv); e != "" {return {}, e}

	if listen := get(m, "web", "listen"); listen != "" {
		ok: bool
		if cfg.web.listen, ok = net.parse_endpoint(listen); !ok || cfg.web.listen.port == 0 {
			return {}, fmt.tprintf("config: [web] listen: expected ADDRESS:PORT, got %q", listen)
		}
		cfg.web.enabled = true
		cfg.web.url = strings.clone(strings.trim_right(get(m, "web", "url"), "/"))
		if cfg.web.url != "" && !strings.has_prefix(cfg.web.url, "https://") && !strings.has_prefix(cfg.web.url, "http://") {
			return {}, "config: [web] url must start with https:// or http://"
		}
		// systemd sets STATE_DIRECTORY for a unit with StateDirectory=.
		cfg.web.data_dir = strings.clone(get(m, "web", "data_dir", getenv("STATE_DIRECTORY")))
		if cfg.web.data_dir == "" {
			return {}, "config: [web] data_dir is required (systemd's StateDirectory= also sets it)"
		}
		if cfg.web.history_days, e = get_int(m, "web", "history_days", 90); e != "" {return {}, e}
		if cfg.web.history_days < 1 {
			return {}, "config: [web] history_days must be at least 1"
		}
		if get(m, "web", "metrics_token_env") != "" || get(m, "web", "metrics_token_file") != "" {
			if cfg.web.metrics_token, e = secret(m, "web", "metrics_token", getenv); e != "" {return {}, e}
			cfg.web.metrics_token = strings.clone(cfg.web.metrics_token)
		}
		if cfg.web.login, e = forgejo_login_config(m, cfg.forgejo_url, cfg.web, getenv); e != "" {return {}, e}
	} else if "web" in m {
		return {}, "config: [web] listen is required"
	}

	if cfg.cache, e = cache_config(m, getenv); e != "" {return {}, e}

	if "notify" in m {
		if cfg.notify.url, e = secret(m, "notify", "url", getenv); e != "" {return {}, e}
		if !strings.has_prefix(cfg.notify.url, "https://") && !strings.has_prefix(cfg.notify.url, "http://") {
			return {}, "config: [notify] the address must start with https:// or http://" // without it: it is a secret
		}
		cfg.notify.url = strings.clone(cfg.notify.url)
		if get(m, "notify", "token_env") != "" || get(m, "notify", "token_file") != "" {
			if cfg.notify.token, e = secret(m, "notify", "token", getenv); e != "" {return {}, e}
			cfg.notify.token = strings.clone(cfg.notify.token)
		}
		known := false
		for name, f in notify_format_names {
			if name == get(m, "notify", "format", "json") {
				cfg.notify.format, known = f, true
			}
		}
		if !known {
			return {}, "config: [notify] format must be json, ntfy, slack or discord"
		}
		if cfg.notify.delay, e = get_int(m, "notify", "delay", 120); e != "" {return {}, e}
		if cfg.notify.job_waits, e = get_int(m, "notify", "job_waits", 3600); e != "" {return {}, e}
		cfg.notify.link = cfg.web.url
	}

	if "proxmox" in m {
		return {}, "config: [proxmox] is now [provider.NAME] with type = proxmox (see orcjo.example.ini)"
	}
	providers := make([dynamic]Provider)
	for section in m {
		if !strings.has_prefix(section, "provider.") {
			continue
		}
		pr := Provider{name = strings.clone(section[len("provider."):])}
		if !valid_name(pr.name) {
			return {}, fmt.tprintf("config: [%s]: provider names may only use a-z, 0-9 and -", section)
		}
		type_name := get(m, section, "type")
		ok: bool
		if pr.type, ok = provider_type_by_name(type_name); !ok {
			return {}, fmt.tprintf("config: [%s] type must be one of: %s", section, provider_type_names())
		}
		if pr.data, e = pr.type.open(Provider_Section{section = section, name = pr.name, m = m, getenv = getenv}); e != "" {
			return {}, e
		}
		if size := get(m, section, "max_memory"); size != "" {
			if pr.max_memory, ok = parse_size(size); !ok || pr.max_memory < 1 << 20 {
				return {}, fmt.tprintf("config: [%s] max_memory: expected a size such as 48g, got %q", section, size)
			}
			if pr.type.memory_each != nil && pr.type.memory_each(&pr) > pr.max_memory {
				return {}, fmt.tprintf("config: [%s] max_memory: a single machine there has %s", section, gib_text(pr.type.memory_each(&pr)))
			}
		}
		append(&providers, pr)
	}
	if len(providers) == 0 {
		return {}, "config: no [provider.NAME] sections"
	}
	slice.sort_by(providers[:], proc(a, b: Provider) -> bool {return a.name < b.name})
	cfg.providers = providers[:]

	pools := make([dynamic]Pool)
	for section in m {
		if !strings.has_prefix(section, "pool.") {
			continue
		}
		p: Pool
		p.name = strings.clone(section[len("pool."):])
		if !valid_name(p.name) {
			return {}, fmt.tprintf("config: [%s]: pool names may only use a-z, 0-9 and -", section)
		}
		prov_name := get(m, section, "provider")
		if prov_name == "" {
			if len(cfg.providers) > 1 {
				return {}, fmt.tprintf("config: [%s] provider is required when there is more than one provider", section)
			}
			prov_name = cfg.providers[0].name
		}
		found := false
		for pr, i in cfg.providers {
			if pr.name == prov_name {
				p.provider = i
				found = true
			}
		}
		if !found {
			return {}, fmt.tprintf("config: [%s] provider: no [provider.%s]", section, prov_name)
		}
		prov := &cfg.providers[p.provider]
		p.labels = split_list(get(m, section, "labels"))
		if len(p.labels) == 0 {
			return {}, fmt.tprintf("config: [%s] labels is required", section)
		}
		switch get(m, section, "os", "linux") {
		case "linux":
			p.os = .Linux
		case "windows":
			p.os = .Windows
		case:
			return {}, fmt.tprintf("config: [%s] os must be linux or windows", section)
		}
		ok: bool
		if p.scope, ok = scope_prefix(get(m, section, "scope", "global")); !ok {
			return {}, fmt.tprintf("config: [%s] scope must be global, org:NAME, repo:OWNER/NAME or user", section)
		}
		p.repos = split_list(get(m, section, "repos"))
		for r in p.repos {
			if !valid_repo_pattern(r) {
				return {}, fmt.tprintf("config: [%s] repos: expected owner/name or owner/*, got %q", section, r)
			}
		}
		if prov.type.shared_kernel {
			if p.os != .Linux {
				return {}, fmt.tprintf("config: [%s] os: provider %s (%s) only runs linux jobs", section, prov.name, prov.type.name)
			}
			if len(p.repos) == 0 && p.scope == "admin" {
				return {}, fmt.tprintf("config: [%s] repos is required: jobs on provider %s (%s) share the host's kernel, so name the repositories you trust (owner/name, owner/*)", section, prov.name, prov.type.name)
			}
		}
		tpls := make([dynamic]Template)
		named := make([dynamic]Template_Ref)
		for t in split_list(get(m, section, "templates")) {
			if ref, is_ref, rok := parse_template_ref(t); is_ref {
				switch {
				case !rok:
					return {}, fmt.tprintf("config: [%s] templates: expected @NAME (a-z, 0-9 and -), got %q", section, t)
				case ref.node != "" && prov.type.nodes == nil:
					return {}, fmt.tprintf("config: [%s] templates: provider %s (%s) has no nodes: write @%s", section, prov.name, prov.type.name, ref.name)
				}
				append(&named, ref)
				continue
			}
			tpl, tok := prov.type.parse_template(t)
			if !tok || !valid_tag_value(tpl.id) || !valid_tag_value(tpl.node) {
				return {}, fmt.tprintf("config: [%s] templates: expected %s or @NAME, got %q", section, prov.type.template_syntax, t)
			}
			append(&tpls, tpl)
		}
		p.templates = tpls[:]
		p.named = named[:]
		if len(p.templates) == 0 && len(p.named) == 0 {
			return {}, fmt.tprintf("config: [%s] templates is required (%s or @NAME, ...)", section, prov.type.template_syntax)
		}
		if p.max, e = get_int(m, section, "max", 1); e != "" {return {}, e}
		if p.repo_max, e = get_int(m, section, "repo_max", 0); e != "" {return {}, e}
		if p.priority, e = get_int(m, section, "priority", 0); e != "" {return {}, e}
		if p.boot_timeout, e = get_int(m, section, "boot_timeout", 300); e != "" {return {}, e}
		if p.assign_timeout, e = get_int(m, section, "assign_timeout", 600); e != "" {return {}, e}
		if p.max_lifetime, e = get_int(m, section, "max_lifetime", 3 * 3600); e != "" {return {}, e}
		if p.warm, e = get_int(m, section, "warm", 0); e != "" {return {}, e}
		if p.warm > p.max {
			return {}, fmt.tprintf("config: [%s] warm (%d) may not exceed max (%d)", section, p.warm, p.max)
		}
		if p.warm > 0 && !supports_warm(prov) {
			return {}, fmt.tprintf("config: [%s] warm: provider %s (%s) does not support warm machines", section, prov.name, prov.type.name)
		}
		if !cfg.warm {
			p.warm = 0
		}
		if p.warm_hours, ok = parse_warm_hours(split_list(get(m, section, "warm_hours"))); !ok {
			return {}, fmt.tprintf("config: [%s] warm_hours: expected times such as Mon-Fri 08:00-18:00, Sat 10:00-14:00, got %q", section, get(m, section, "warm_hours"))
		}
		if p.warm_max_age, e = get_int(m, section, "warm_max_age", 3600); e != "" {return {}, e}
		if p.keep_failed, e = get_int(m, section, "keep_failed", 0); e != "" {return {}, e}
		if p.keep_failed != 0 {
			switch {
			case p.keep_failed < KEEP_AT_LEAST:
				return {}, fmt.tprintf("config: [%s] keep_failed is in seconds, and at least %d (0: keep none)", section, KEEP_AT_LEAST)
			case p.max < 2:
				return {}, fmt.tprintf("config: [%s] keep_failed needs max = 2 or more: a kept machine takes one of the pool's places", section)
			case prov.type.set_tags == nil:
				return {}, fmt.tprintf("config: [%s] keep_failed: provider %s (%s) can't keep a machine", section, prov.name, prov.type.name)
			}
		}
		append(&pools, p)
	}
	if len(pools) == 0 {
		return {}, "config: no [pool.NAME] sections"
	}
	// The order in which they are tried (find_pools).
	slice.sort_by(pools[:], proc(a, b: Pool) -> bool {return a.priority > b.priority if a.priority != b.priority else a.name < b.name})
	cfg.pools = pools[:]

	defs := make([dynamic]Definition)
	for section in m {
		if !strings.has_prefix(section, "template.") {
			continue
		}
		def := Definition{name = strings.clone(section[len("template."):])}
		if !valid_name(def.name) {
			return {}, fmt.tprintf("config: [%s]: template names may only use a-z, 0-9 and -", section)
		}
		ok: bool
		if def.base, ok = distro_by_name(get(m, section, "base")); !ok {
			return {}, fmt.tprintf("config: [%s] base must be one of: %s", section, strings.join(distro_names(), ", ", context.temp_allocator))
		}
		def.nodes = split_list(get(m, section, "nodes"))
		for n in def.nodes {
			if !valid_tag_value(n) || strings.contains(n, ":") {
				return {}, fmt.tprintf("config: [%s] nodes: not a node's name: %q", section, n)
			}
		}
		def.net = strings.clone(get(m, section, "net", "bridge=vmbr0"))
		def.storage = strings.clone(get(m, section, "storage", "local-zfs"))
		def.vga = strings.clone(get(m, section, "vga", "std" if def.base.windows else "serial0"))
		def.iso = strings.clone(get(m, section, "iso", def.base.iso))
		def.tools = split_list(get(m, section, "tools"))
		def.provision = strings.clone(get(m, section, "provision"))
		switch get(m, section, "test", "on") {
		case "on", "true", "yes", "1":
			def.test = true
		case "off", "false", "no", "0":
		case:
			return {}, fmt.tprintf("config: [%s] test must be on or off", section)
		}
		switch get(m, section, "updates", "on") {
		case "on", "true", "yes", "1":
			def.updates = true
		case "off", "false", "no", "0":
		case:
			return {}, fmt.tprintf("config: [%s] updates must be on or off", section)
		}
		if def.base.windows {
			if !plain_file_name(def.iso) {
				return {}, fmt.tprintf("config: [%s] iso: expected the file name of the Windows ISO, without a directory, got %q", section, def.iso)
			}
			if len(def.tools) > WIN_TOOL_LISTS_MAX {
				return {}, fmt.tprintf("config: [%s] tools: at most %d lists", section, WIN_TOOL_LISTS_MAX)
			}
			for name, i in def.tools {
				if e = tool_list_exists(name); e != "" {
					return {}, fmt.tprintf("config: [%s] tools: %s", section, e)
				}
				if slice.contains(def.tools[:i], name) {
					return {}, fmt.tprintf("config: [%s] tools: %s is there twice", section, name)
				}
			}
			if def.provision != "" && (!strings.has_prefix(def.provision, "/") || !os.is_file(def.provision)) {
				return {}, fmt.tprintf("config: [%s] provision: no file %q on OrcJo's host (give its whole path)", section, def.provision)
			}
		} else {
			for key in ([]string{"iso", "provision", "tools", "updates"}) {
				if get(m, section, key) != "" {
					return {}, fmt.tprintf("config: [%s] %s is for a Windows base only", section, key)
				}
			}
		}
		if def.rebuild, ok = parse_rebuild(get(m, section, "rebuild")); !ok {
			return {}, fmt.tprintf("config: [%s] rebuild: expected a time between builds (7d, 12h) or a time of day (Sun 03:00, 03:00), got %q", section, get(m, section, "rebuild"))
		}
		if def.keep, e = get_int(m, section, "keep", 1); e != "" {return {}, e}
		if def.keep < 0 || def.keep > 20 {
			return {}, fmt.tprintf("config: [%s] keep must be 0 to 20", section)
		}
		provs := make([dynamic]int)
		for name in split_list(get(m, section, "providers")) {
			found := -1
			for pr, i in cfg.providers {
				if pr.name == name {
					found = i
				}
			}
			if found < 0 {
				return {}, fmt.tprintf("config: [%s] providers: no [provider.%s]", section, name)
			}
			if slice.contains(provs[:], found) {
				return {}, fmt.tprintf("config: [%s] providers: %s is there twice", section, name)
			}
			append(&provs, found)
		}
		if len(provs) == 0 {
			return {}, fmt.tprintf("config: [%s] providers is required: where the template is built", section)
		}
		def.providers = provs[:]
		for i in def.providers {
			pr := &cfg.providers[i]
			if pr.type.build == nil {
				return {}, fmt.tprintf("config: [%s] providers: OrcJo can't build templates on %s (%s) yet: use the scripts in templates/", section, pr.name, pr.type.name)
			}
			if pr.type.build_check != nil {
				if why := pr.type.build_check(pr, def); why != "" {
					return {}, fmt.tprintf("config: [%s] %s", section, why)
				}
			}
			if need := build_memory(pr, def); pr.max_memory > 0 && need > pr.max_memory {
				return {}, fmt.tprintf("config: [%s] providers: a build needs %s of memory, more than the max_memory of %s", section, gib_text(need), pr.name)
			}
		}
		append(&defs, def)
	}
	slice.sort_by(defs[:], proc(a, b: Definition) -> bool {return a.name < b.name})
	cfg.definitions = defs[:]
	return cfg, ""
}

// parse_rebuild reads a definition's `rebuild`: "7d" or "12h" (the time between builds), or
// "Sun 03:00" or "03:00" (a time of day, every week or every day). "" is no schedule.
parse_rebuild :: proc(s: string) -> (r: Rebuild, ok: bool) {
	if s == "" {
		return {}, true
	}
	fields := strings.fields(s, context.temp_allocator)
	clock := fields[len(fields) - 1]
	if hours, sep, minutes := strings.partition(clock, ":"); sep != "" && len(fields) <= 2 {
		h, hok := strconv.parse_int(hours, 10)
		mi, mok := strconv.parse_int(minutes, 10)
		if !hok || !mok || len(minutes) != 2 || h < 0 || h > 23 || mi < 0 || mi > 59 {
			return {}, false
		}
		r = Rebuild{by_clock = true, day = -1, minute = h * 60 + mi}
		if len(fields) == 2 {
			for name, i in ([]string{"sun", "mon", "tue", "wed", "thu", "fri", "sat"}) {
				if strings.equal_fold(fields[0], name) {
					r.day = i
				}
			}
			if r.day < 0 {
				return {}, false
			}
		}
		return r, true
	}
	if len(fields) != 1 || len(s) < 2 {
		return {}, false
	}
	n, nok := strconv.parse_i64_of_base(s[:len(s) - 1], 10)
	unit: i64
	switch s[len(s) - 1] {
	case 'd': unit = 86400
	case 'h': unit = 3600
	}
	if !nok || unit == 0 || n < 1 || n > 3650 {
		return {}, false
	}
	return Rebuild{every = n * unit}, true
}

// rebuild_next returns when a template built at `built` is due to be built anew (unix time), or 0
// if the definition has no schedule. offset is what the server's clock is ahead of UTC, in seconds.
rebuild_next :: proc(r: Rebuild, built, offset: i64) -> i64 {
	switch {
	case r.by_clock:
		there := built + offset
		at := there - there %% 86400 + i64(r.minute) * 60
		// 1 January 1970 was a Thursday.
		for at <= there || (r.day >= 0 && (at / 86400 + 4) %% 7 != i64(r.day)) {
			at += 86400
		}
		return at - offset
	case r.every > 0:
		return built + r.every
	}
	return 0
}

// scope_prefix maps a config scope to the Forgejo API path prefix.
scope_prefix :: proc(s: string) -> (prefix: string, ok: bool) {
	switch {
	case s == "global" || s == "admin":
		return "admin", true
	case s == "user":
		return "user", true
	case strings.has_prefix(s, "org:") && len(s) > 4 && !strings.contains(s[4:], "/"):
		return strings.concatenate({"orgs/", s[4:]}), true
	case strings.has_prefix(s, "repo:") && strings.count(s[5:], "/") == 1:
		return strings.concatenate({"repos/", s[5:]}), true
	}
	return "", false
}

// valid_repo_pattern: owner/name or owner/*. The owner can't be a wildcard.
valid_repo_pattern :: proc(s: string) -> bool {
	owner, _, name := strings.partition(s, "/")
	return owner != "" && name != "" && !strings.contains_any(owner, "* \t") && !strings.contains_any(name, "/ \t") && (name == "*" || !strings.contains(name, "*"))
}

// valid_tag_value: a template id or node goes into tag strings, which are ;-separated.
valid_tag_value :: proc(s: string) -> bool {
	for ch in s {
		switch ch {
		case ';', ' ', '\t', '\n', '\r', ',':
			return false
		}
	}
	return true
}

valid_name :: proc(s: string) -> bool {
	if s == "" || len(s) > 32 {
		return false
	}
	for ch in s {
		switch ch {
		case 'a' ..= 'z', '0' ..= '9', '-':
		case:
			return false
		}
	}
	return true
}

// strip_comment removes a trailing "; comment" or "# comment" (only after whitespace) and trims.
strip_comment :: proc(v: string) -> string {
	for i in 1 ..< len(v) {
		if (v[i] == ';' || v[i] == '#') && (v[i - 1] == ' ' || v[i - 1] == '\t') {
			return strings.trim_space(v[:i])
		}
	}
	return strings.trim_space(v)
}

split_list :: proc(s: string) -> []string {
	out := make([dynamic]string)
	for part in strings.split(s, ",", context.temp_allocator) {
		p := strings.trim_space(part)
		if p != "" {
			append(&out, strings.clone(p))
		}
	}
	return out[:]
}

// load_env_file reads KEY=VALUE lines (optionally quoted) into the process environment.
// For development; in production use the service manager's environment.
load_env_file :: proc(path: string) -> (err: string) {
	data, rerr := os.read_entire_file_from_path(path, context.temp_allocator)
	if rerr != nil {
		return fmt.tprintf("cannot read %s", path)
	}
	for line in strings.split_lines(string(data), context.temp_allocator) {
		l := strings.trim_space(line)
		if l == "" || l[0] == '#' {
			continue
		}
		l = strings.trim_prefix(l, "export ")
		k, sep, v := strings.partition(l, "=")
		if sep == "" {
			continue
		}
		k = strings.trim_space(k)
		v = strings.trim_space(v)
		if len(v) >= 2 && (v[0] == '"' || v[0] == '\'') && v[len(v) - 1] == v[0] {
			v = v[1:len(v) - 1]
		}
		if serr := os.set_env(k, v); serr != nil {
			return fmt.tprintf("cannot set %s", k)
		}
	}
	return ""
}
