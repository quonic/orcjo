package orcjo

// orcjo --check (#51): goes through the setup and says what is wrong with it, before the first job
// finds out. It changes nothing, so it can run beside a working OrcJo.

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

FORGEJO_MIN :: 15 // the first version with the runners' API (forgejo.odin)

Check_Level :: enum {
	Ok,
	Warning, // worth a look, but jobs can run
	Failed,
}

Check_Line :: struct {
	level: Check_Level,
	what:  string, // what was checked
	text:  string, // what was found, and what to do about it
}

Checks :: struct {
	lines: [dynamic]Check_Line,
}

check_note :: proc(c: ^Checks, level: Check_Level, what: string, format: string, args: ..any) {
	line := Check_Line{level, what, fmt.tprintf(format, ..args)}
	for l in c.lines { // two templates on one node
		if l == line {
			return
		}
	}
	append(&c.lines, line)
}

// check_print writes the lines, and says whether none of them failed.
check_print :: proc(c: ^Checks) -> (good: bool) {
	names := [Check_Level]string{.Ok = "ok     ", .Warning = "warning", .Failed = "FAILED "}
	failed, warnings := 0, 0
	for l in c.lines {
		fmt.printfln("%s  %s: %s", names[l.level], l.what, l.text)
		failed += int(l.level == .Failed)
		warnings += int(l.level == .Warning)
	}
	fmt.printfln("%d checks, %d failed, %d warnings", len(c.lines), failed, warnings)
	return failed == 0
}

// check_setup checks everything the configuration names.
check_setup :: proc(c: ^Checks, cfg: ^Config, fj: Forgejo, text: string) {
	for w in config_warnings(text) {
		check_note(c, .Warning, "configuration", "%s", w)
	}
	check_note(c, .Ok, "configuration", "%d providers, %d pools, %d templates to build", len(cfg.providers), len(cfg.pools), len(cfg.definitions))
	for def in cfg.definitions {
		if _, err := windows_tool_files(def); err != "" {
			check_note(c, .Failed, fmt.tprintf("template %s", def.name), "%s", err)
		}
	}
	check_forgejo(c, cfg, fj)
	machines := make([][]Machine, len(cfg.providers), context.temp_allocator)
	nodes := make([][]Node, len(cfg.providers), context.temp_allocator)
	up := make([]bool, len(cfg.providers), context.temp_allocator)
	for &pr, i in cfg.providers {
		machines[i], nodes[i], up[i] = check_provider(c, cfg, &pr, i)
	}
	for pool in cfg.pools {
		if !up[pool.provider] {
			check_note(c, .Warning, fmt.tprintf("pool %s", pool.name), "not checked, because provider %s does not answer", cfg.providers[pool.provider].name)
			continue
		}
		check_pool(c, cfg, pool, machines[pool.provider], nodes[pool.provider])
	}
	if cfg.cache.url != "" {
		resp, err := fj.transport({method = "GET", url = strings.concatenate({cfg.cache.url, "/"}, context.temp_allocator), timeout = CACHE_TRY_TIMEOUT})
		switch {
		case err != "":
			check_note(c, .Warning, "cache server", "%s. Jobs run without a cache until it answers", err)
		case resp.status != 200:
			check_note(c, .Warning, "cache server", "it answers HTTP %d. Jobs run without a cache until that is mended", resp.status)
		case:
			check_note(c, .Ok, "cache server", "it answers")
		}
	}
	if cfg.notify.url != "" {
		check_note(c, .Ok, "notifications", "they are on; orcjo --test-notify sends a message")
	}
}

@(private = "file")
check_forgejo :: proc(c: ^Checks, cfg: ^Config, fj: Forgejo) {
	Version :: struct {
		version: string,
	}
	v: Version
	status, err := fj_call(fj, "GET", "version", &v)
	switch {
	case status == 401 || status == 403:
		check_note(c, .Failed, "Forgejo", "it refuses the token: %s. Check [forgejo] token_env or token_file", err)
		return
	case err != "":
		check_note(c, .Failed, "Forgejo", "%s. Check [forgejo] url", err)
		return
	}
	major, _, _ := strings.partition(v.version, ".")
	if n, ok := strconv.parse_int(major, 10); !ok || n < FORGEJO_MIN {
		check_note(c, .Failed, "Forgejo", "its version is %s, and OrcJo needs %d or newer", v.version, FORGEJO_MIN)
	} else {
		check_note(c, .Ok, "Forgejo", "version %s", v.version)
	}

	scopes := make([dynamic]string, 0, 4, context.temp_allocator)
	outer: for pool in cfg.pools {
		for s in scopes {
			if s == pool.scope {
				continue outer
			}
		}
		append(&scopes, pool.scope)
	}
	for scope in scopes {
		what := fmt.tprintf("Forgejo, scope %s", scope)
		jobs, jerr := fj_waiting_jobs(fj, scope)
		if jerr != "" {
			check_note(c, .Failed, what, "the waiting jobs can't be listed: %s. %s", jerr, check_token_help(scope))
			continue
		}
		runners, rerr := fj_list_runners(fj, scope)
		if rerr != "" {
			check_note(c, .Failed, what, "the runners can't be listed: %s. %s", rerr, check_token_help(scope))
			continue
		}
		// Whether the token may make and remove runners, without making one: there is never a runner 0,
		// so Forgejo says 404 to a token that may remove runners, and 403 to another.
		dstatus, derr := fj_call(fj, "DELETE", fmt.tprintf("%s/actions/runners/0", scope), cast(^int)nil)
		if derr != "" && dstatus != 404 {
			check_note(c, .Failed, what, "the token can't change runners: %s. %s", derr, check_token_help(scope))
			continue
		}
		check_note(c, .Ok, what, "the token can read jobs and change runners (%d jobs waiting or running, %d runners)", len(jobs), len(runners))
	}
	// To tell a job's repository: for `repos`, the history, and the links on the pages.
	if status, err = fj_call(fj, "GET", "repos/search?limit=1", cast(^int)nil); err != "" {
		listed := false
		for pool in cfg.pools {
			listed |= len(pool.repos) > 0
		}
		lost := "The results and run times of jobs stay unknown"
		if listed {
			lost = "Pools with a `repos` list take no jobs"
		} else if cfg.cache.url != "" {
			lost = "The results and run times of jobs stay unknown, and jobs run without the cache"
		}
		check_note(c, .Failed if listed else .Warning, "Forgejo, repositories", "they can't be read: %s. %s. The token needs read:repository", err, lost)
	} else {
		check_note(c, .Ok, "Forgejo, repositories", "the token can read them")
	}
}

@(private = "file")
check_token_help :: proc(scope: string) -> string {
	kind, _, _ := strings.partition(scope, "/")
	switch kind {
	case "admin": return "The token needs write:admin, and its user must be an administrator of Forgejo"
	case "orgs": return "The token needs write:organization, and its user must be an owner of the organization"
	case "repos": return "The token needs write:repository, and its user must be an administrator of the repository"
	}
	return "The token needs write:user"
}

@(private = "file")
check_provider :: proc(c: ^Checks, cfg: ^Config, pr: ^Provider, index: int) -> (machines: []Machine, nodes: []Node, up: bool) {
	what := fmt.tprintf("provider %s", pr.name)
	err: string
	if machines, err = pr.type.list(pr); err != "" {
		check_note(c, .Failed, what, "%s", err)
		return
	}
	templates, own := 0, 0
	for m in machines {
		templates += int(m.template)
		_, mine := parse_owned(m)
		own += int(mine)
	}
	check_note(c, .Ok, what, "it answers: %d templates, %d machines of OrcJo's", templates, own)
	if pr.type.nodes != nil {
		if nodes, err = pr.type.nodes(pr); err != "" {
			check_note(c, .Failed, what, "the nodes can't be listed: %s", err)
			return machines, nil, false
		}
	}
	if pr.type.check != nil {
		defs := make([dynamic]Definition, 0, 4, context.temp_allocator)
		for def in cfg.definitions {
			for i in def.providers {
				if i == index {
					append(&defs, def)
				}
			}
		}
		pr.type.check(pr, defs[:], c)
	}
	return machines, nodes, true
}

// check_pool: whether a job can get a machine in a pool.
@(private = "file")
check_pool :: proc(c: ^Checks, cfg: ^Config, pool: Pool, machines: []Machine, nodes: []Node) {
	what := fmt.tprintf("pool %s", pool.name)
	pr := &cfg.providers[pool.provider]
	if pool.max == 0 {
		check_note(c, .Warning, what, "max = 0: it takes no jobs")
		return
	}
	places := make([dynamic]string, 0, 4, context.temp_allocator)
	for t in pool_templates(pool, machines) {
		name := fmt.tprintf("%s%s", t.id, on_node(t.node))
		listed := false
		for m in machines { // on libvirt, a domain without OrcJo's tags may be a template too
			listed |= m.id == t.id && m.node == t.node && (m.template || pr.type.nodes == nil)
		}
		if pr.type.nodes != nil {
			known, online := node_state(nodes, t.node)
			if !known {
				check_note(c, .Failed, what, "template %s: there is no such node. Change `templates`", name)
				continue
			}
			if !online {
				check_note(c, .Warning, what, "template %s is of no use now: the node is not online", name)
				continue
			}
		}
		if pr.type.check_template != nil {
			listed = pr.type.check_template(pr, t, listed, c)
		} else if !listed {
			check_note(c, .Failed, what, "there is no template %s. Build it, or change `templates`", name)
		}
		if listed {
			append(&places, name)
		}
	}
	coming := false // a template that OrcJo will build by itself
	for ref in pool.named {
		if _, _, found := check_newest(machines, ref); !found {
			planned := false
			for def in cfg.definitions {
				planned |= def.name == ref.name && def.rebuild != {} && slice.contains(def.providers, pool.provider) && (ref.node == "" || slice.contains(def.nodes, ref.node))
			}
			coming |= planned
			// With another template the pool runs all the same.
			check_note(c, .Warning if planned || len(places) > 0 else .Failed, what, "no template is built for @%s%s%s", ref.name, on_node(ref.node), " yet. OrcJo builds it once it runs" if planned else ". Build it on the Templates page or with the scripts in templates/")
		}
	}
	if len(places) > 0 {
		check_note(c, .Ok, what, "%d at most, for %s, from %s", pool.max, strings.join(pool.labels, ", ", context.temp_allocator), strings.join(places[:], ", ", context.temp_allocator))
	} else if coming {
		check_note(c, .Warning, what, "it has no template to make machines from yet, so its jobs wait until one is built")
	} else {
		check_note(c, .Failed, what, "it has no template to make machines from now, so its jobs would wait")
	}
}

// node_state: whether the platform has a node of this name, and whether it is online.
node_state :: proc(nodes: []Node, name: string) -> (known, online: bool) {
	for n in nodes {
		if n.name == name {
			return true, n.online
		}
	}
	return
}

// check_newest finds the template that a pool's @NAME or @NAME:node stands for.
@(private = "file")
check_newest :: proc(machines: []Machine, ref: Template_Ref) -> (id, node: string, found: bool) {
	for m in machines {
		if ref.node == "" || ref.node == m.node {
			if id, _, found = newest_template(machines, ref.name, m.node); found {
				return id, m.node, true
			}
		}
	}
	return
}
