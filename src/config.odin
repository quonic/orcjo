package orcjo

// Configuration: an INI file for structure, environment variables for secrets.
// See orcjo.example.ini.

import "core:encoding/ini"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

Os_Kind :: enum {
	Linux,
	Windows,
}

Template :: struct {
	node: string,
	vmid: int,
}

Pool :: struct {
	name:           string, // [a-z0-9-], also used in VM tags
	labels:         []string, // runner label names this pool serves (runs-on)
	os:             Os_Kind,
	scope:          string, // Forgejo API scope prefix: admin | orgs/X | repos/X/Y | user
	templates:      []Template, // one template per node (linked clones are node-local on ZFS)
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
	pve_urls:       []string, // API endpoints, tried in order when one is down
	pve_token_id:   string,
	pve_secret:     string,
	pve_resolve:    []string,
	pve_pool:       string, // PVE resource pool that holds OrcJo's VMs
	warm:           bool, // [orcjo] warm = on|off; off sets every pool's warm to 0
	pools:          []Pool, // sorted by name
}

// config_load parses the INI text. Secrets are looked up with getenv (injectable for tests).
config_load :: proc(src: string, getenv: proc(key: string) -> string, allocator := context.allocator) -> (cfg: Config, err: string) {
	context.allocator = allocator
	m, aerr := ini.load_map_from_string(src, allocator)
	if aerr != nil {
		return {}, "config: out of memory"
	}

	get :: proc(m: ini.Map, section, key: string, def := "") -> string {
		if s, ok := m[section]; ok {
			if v, ok2 := s[key]; ok2 {
				return strip_comment(v)
			}
		}
		return def
	}
	get_int :: proc(m: ini.Map, section, key: string, def: int) -> (int, string) {
		v := get(m, section, key)
		if v == "" {
			return def, ""
		}
		n, ok := strconv.parse_int(v)
		if !ok || n < 0 {
			return 0, fmt.tprintf("config: [%s] %s: not a non-negative integer: %q", section, key, v)
		}
		return n, ""
	}
	secret :: proc(m: ini.Map, section, key: string, getenv: proc(key: string) -> string) -> (string, string) {
		// key_env = VAR names an environment variable; key_file = path reads a file.
		if name := get(m, section, fmt.tprintf("%s_env", key)); name != "" {
			v := strings.trim_space(getenv(name))
			if v == "" {
				return "", fmt.tprintf("config: [%s] %s_env: environment variable %s is empty", section, key, name)
			}
			return v, ""
		}
		if path := get(m, section, fmt.tprintf("%s_file", key)); path != "" {
			data, rerr := os.read_entire_file_from_path(path, context.allocator)
			if rerr != nil {
				return "", fmt.tprintf("config: [%s] %s_file: cannot read %s", section, key, path)
			}
			return strings.trim_space(string(data)), ""
		}
		return "", fmt.tprintf("config: [%s] needs %s_env or %s_file", section, key, key)
	}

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

	cfg.pve_urls = split_list(get(m, "proxmox", "url"))
	if len(cfg.pve_urls) == 0 {return {}, "config: [proxmox] url is required"}
	for u in cfg.pve_urls {
		if !strings.has_prefix(u, "https://") && !strings.has_prefix(u, "http://") {
			return {}, fmt.tprintf("config: [proxmox] url: not an http(s) URL: %q", u)
		}
	}
	if cfg.pve_token_id, e = secret(m, "proxmox", "token_id", getenv); e != "" {return {}, e}
	if cfg.pve_secret, e = secret(m, "proxmox", "token_secret", getenv); e != "" {return {}, e}
	cfg.pve_resolve = split_list(get(m, "proxmox", "resolve"))
	cfg.pve_pool = strings.clone(get(m, "proxmox", "pool", "orcjo"))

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
		tpls := make([dynamic]Template)
		for t in split_list(get(m, section, "templates")) {
			node, _, id := strings.partition(t, ":")
			vmid, vok := strconv.parse_int(id)
			if node == "" || !vok {
				return {}, fmt.tprintf("config: [%s] templates: expected node:vmid, got %q", section, t)
			}
			append(&tpls, Template{node = node, vmid = vmid})
		}
		p.templates = tpls[:]
		if len(p.templates) == 0 {
			return {}, fmt.tprintf("config: [%s] templates is required (node:vmid, ...)", section)
		}
		if p.max, e = get_int(m, section, "max", 1); e != "" {return {}, e}
		if p.boot_timeout, e = get_int(m, section, "boot_timeout", 300); e != "" {return {}, e}
		if p.assign_timeout, e = get_int(m, section, "assign_timeout", 600); e != "" {return {}, e}
		if p.max_lifetime, e = get_int(m, section, "max_lifetime", 3 * 3600); e != "" {return {}, e}
		if p.warm, e = get_int(m, section, "warm", 0); e != "" {return {}, e}
		if p.warm > p.max {
			return {}, fmt.tprintf("config: [%s] warm (%d) may not exceed max (%d)", section, p.warm, p.max)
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
