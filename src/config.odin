package orcjo

// Configuration: an INI file for structure, environment variables for secrets.
// See orcjo.example.ini.

import "core:encoding/ini"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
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
	max:            int, // concurrent VMs
	boot_timeout:   int, // seconds until the guest agent must answer
	assign_timeout: int, // seconds a VM may wait without its runner becoming active
	max_lifetime:   int, // seconds before a job VM is killed regardless
	warm:           int, // VMs kept cloned, booted and waiting for a job (0 = none); counts against max
	warm_max_age:   int, // seconds before a warm VM is replaced
}

Config :: struct {
	poll_interval:  int, // seconds
	log_level:      string,
	forgejo_url:    string,
	forgejo_token:  string,
	providers:      []Provider, // sorted by name
	warm:           bool, // [orcjo] warm = on|off; off sets every pool's warm to 0
	pools:          []Pool, // sorted by name
	web:            Web_Config,
}

// Web_Config: the [web] section. Without `listen` there is no web interface.
Web_Config :: struct {
	enabled:       bool,
	listen:        net.Endpoint,
	url:           string, // what people open in the browser; https there makes the session cookie https-only
	data_dir:      string, // where the database is
	history_days:  int, // how long the history of a job is kept
	metrics_token: string, // what a monitoring system sends to read /metrics; "" for none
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
	} else if "web" in m {
		return {}, "config: [web] listen is required"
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
		if p.warm_max_age, e = get_int(m, section, "warm_max_age", 3600); e != "" {return {}, e}
		append(&pools, p)
	}
	if len(pools) == 0 {
		return {}, "config: no [pool.NAME] sections"
	}
	slice.sort_by(pools[:], proc(a, b: Pool) -> bool {return a.name < b.name})
	cfg.pools = pools[:]
	return cfg, ""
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
