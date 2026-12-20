package orcjo

// Is a new template any good (#48)? Before a build gives its template the tags that make pools use
// it, it makes one machine from it and waits until that machine waits for a job. And if a template
// turns out bad later, someone can set it aside: pools then go back to the one before.
//
// A template that was set aside carries TAG_REJECTED. The schedule still counts it as the last build,
// so OrcJo does not build the same one again at once.

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:time"

TRIAL_TIME_LINUX :: 10 * time.Minute
TRIAL_TIME_WINDOWS :: 40 * time.Minute // specialize, OOBE and the first logon
TEMPLATE_GONE_HOLD :: time.Minute // a list may show a removed template for a while: pools can't go back to it
BOOTSTRAP_READY :: "waiting for a job" // what the bootstraps write, see templates/ and images/

// build_trial tests the template that a build has made. A provider's build calls it when the template
// can be cloned, but before it has a template's tags. The machine carries the build's tags, so a crash
// leaves nothing behind.
build_trial :: proc(p: ^Provider, b: ^Build, template: string) -> (err: string) {
	if !b.def.test {
		return
	}
	build_log(b, "testing the template: a machine made from it must wait for a job")
	started := time.now()
	defer build_trial_machine(b, "")
	id: string
	{
		build_lock(b)
		defer build_unlock(b)
		if id, err = p.type.new_id(p, b.def.name); err != "" {
			return fmt.tprintf("testing the template: new id: %s", err)
		}
		build_trial_machine(b, id)
		if err = p.type.create(p, {template = {node = b.node, id = template}, id = id, pool = b.def.name, tags = build_tags(b.def.name), description = "OrcJo tests a new template with this machine."}); err != "" {
			return fmt.tprintf("testing the template: making a machine from it: %s", err)
		}
	}
	defer {
		if serr := p.type.stop(p, b.node, id); serr != "" {
			build_log(b, "stopping the test machine %s: %s", id, serr)
		}
		if derr := p.type.destroy(p, b.node, id); derr != "" {
			build_log(b, "removing the test machine %s: %s", id, derr)
		}
	}
	if err = p.type.start(p, b.node, id); err != "" {
		return fmt.tprintf("testing the template: starting machine %s: %s", id, err)
	}

	kind := Os_Kind.Windows if b.def.base.windows else Os_Kind.Linux
	limit := TRIAL_TIME_WINDOWS if b.def.base.windows else TRIAL_TIME_LINUX
	off := 0
	for {
		ready, is_off := build_trial_look(p, b, id, kind)
		if ready {
			build_log(b, "the test machine %s waits for a job, after %d s", id, int(time.duration_seconds(time.since(started))))
			return ""
		}
		off = off + 1 if is_off else 0 // a list may lag behind the start
		late := time.since(started) > limit
		if off >= 3 || late {
			words, werr := "", "it is off"
			if p.type.logs != nil {
				words, werr = p.type.logs(p, b.node, id, kind)
			}
			build_output(b, fmt.tprintf("%s\n", machine_log_clean(words) if words != "" else fmt.tprintf("The test machine's log: %s.", werr)))
			if late {
				return fmt.tprintf("the template does not work: a machine made from it was not ready for a job after %d minutes", int(time.duration_minutes(limit)))
			}
			return "the template does not work: a machine made from it switched itself off"
		}
		if !build_wait(b, 3 * time.Second) {
			return BUILD_STOPPED
		}
	}
}

// build_trial_look: whether the test machine is ready for a job, or off. What it takes of the build's
// temporary memory is given back.
@(private = "file")
build_trial_look :: proc(p: ^Provider, b: ^Build, id: string, kind: Os_Kind) -> (ready, off: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	st, err := p.type.status(p, b.node, id)
	if err == "" && st.status == "stopped" {
		return false, true
	}
	if !p.type.agent_ping(p, b.node, id) {
		return
	}
	if p.type.logs == nil {
		return true, false
	}
	words, _ := p.type.logs(p, b.node, id, kind)
	return strings.contains(words, BOOTSTRAP_READY), false
}

// build_trial_machine names the machine the build tests its template with ("": none any more), so that
// the main loop knows it is no leftover.
@(private = "file")
build_trial_machine :: proc(b: ^Build, id: string) {
	if b.d == nil {
		return
	}
	sync.guard(&b.d.mu)
	delete(b.trial)
	b.trial = strings.clone(id)
}

// ---- setting a template aside ----

// Template_Mark: a template someone sets aside, or wants used again (Shared_Snapshot.template_marks,
// by template key).
Template_Mark :: struct {
	user:   string, // heap
	reject: bool,
}

template_rejected :: proc(tags: string) -> bool {
	for tag in strings.split(tags, ";", context.temp_allocator) {
		if strings.trim_space(tag) == TAG_REJECTED {
			return true
		}
	}
	return false
}

// template_before finds the template that pools go back to if m is set aside: the newest usable one
// before it, if m itself is the newest usable one there.
template_before :: proc(machines: []Machine, m: Machine) -> (id: string, ok: bool) {
	name, built := template_of(m) or_return
	if template_rejected(m.tags) {
		return
	}
	best: i64 = -1
	for other in machines {
		other_name, at := template_of(other) or_continue
		if other_name != name || other.node != m.node || other.id == m.id || template_rejected(other.tags) {
			continue
		}
		if at > built {
			return "", false
		}
		if at > best && at < built {
			best, id = at, other.id
		}
	}
	return id, best >= 0
}

// template_mark_ask notes that someone sets a template aside, or takes that back. Web thread; the
// caller holds s.mu.
template_mark_ask :: proc(s: ^Shared_Snapshot, key, user: string, reject: bool) {
	if old, found := s.template_marks[key]; found {
		delete(old.user)
	}
	key_put(&s.template_marks, key, Template_Mark{user = strings.clone(user), reject = reject})
}

// mark_templates does what template_mark_ask noted. What a provider that does not answer has waits.
// removals: the templates someone wants removed in this tick; pools can't go back to those. changed:
// the providers whose templates it set aside or took back.
mark_templates :: proc(d: ^Daemon, tp: []Tick_Provider, removals: map[string]string) -> (changed: []bool) {
	changed = make([]bool, len(d.cfg.providers), context.temp_allocator)
	old := make([dynamic]string, 0, 2, context.temp_allocator)
	for key, at in d.removed {
		if time.since(at) > TEMPLATE_GONE_HOLD {
			append(&old, key)
		}
	}
	for key in old {
		key_drop(&d.removed, key)
	}
	if d.shared == nil {
		return
	}
	marks := make(map[string]Template_Mark, 2, context.temp_allocator)
	{
		sync.guard(&d.shared.mu)
		done := make([dynamic]string, 0, 2, context.temp_allocator)
		for key, mark in d.shared.template_marks {
			provider, _, _ := strings.partition(key, "/")
			for pr, i in d.cfg.providers {
				if pr.name == provider && tp[i].ok {
					marks[strings.clone(key, context.temp_allocator)] = Template_Mark{strings.clone(mark.user, context.temp_allocator), mark.reject}
					delete(mark.user)
					append(&done, key)
				}
			}
		}
		for key in done {
			key_drop(&d.shared.template_marks, key)
		}
	}
	if len(marks) == 0 {
		return
	}
	for &pr, pi in d.cfg.providers {
		if pr.type.mark_template == nil || !tp[pi].ok {
			continue
		}
		stay := make([dynamic]Machine, 0, len(tp[pi].machines), context.temp_allocator)
		for m in tp[pi].machines {
			if key := template_key(pr.name, m.node, m.id); key not_in removals && key not_in d.removed {
				append(&stay, m)
			}
		}
		for m in stay {
			mark := marks[template_key(pr.name, m.node, m.id)] or_continue
			if _, _, finished := template_of(m); !finished || template_rejected(m.tags) == mark.reject {
				continue
			}
			what := "use it again"
			if mark.reject {
				before, found := template_before(stay[:], m)
				if !found {
					log.warnf("template %s on %s%s: %q wants pools to go back, but there is none before it any more", m.id, pr.name, on_node(m.node), mark.user)
					continue
				}
				what = fmt.tprintf("go back to %s", before)
			}
			log.infof("template %s on %s%s: %q wants pools to %s", m.id, pr.name, on_node(m.node), mark.user, what)
			if err := pr.type.mark_template(&pr, m.node, m.id, template_mark_tags(m.tags, mark.reject), mark.reject); err != "" {
				log.errorf("template %s on %s%s: changing its tags: %s", m.id, pr.name, on_node(m.node), err)
			}
			changed[pi] = true // also after an error: it may have been done
		}
	}
	return
}

// build_tag gives a finished template the tags that make pools use it. It tries again: if only the
// answer got lost, the template is in use, and must not go as a failed build's.
build_tag :: proc(p: ^Provider, b: ^Build, id, prefix: string) -> (err: string) {
	tags := strings.concatenate({prefix, template_tags(b.def.name, time.time_to_unix(time.now()))}, context.temp_allocator)
	for try in 0 ..< 3 {
		if try > 0 && !build_wait(b, 5 * time.Second) {
			break
		}
		if err = p.type.set_tags(p, b.node, id, tags, ""); err == "" {
			return ""
		}
	}
	return fmt.tprintf("giving the template its tags: %s", err)
}

// template_mark_tags adds TAG_REJECTED to a template's tags, or takes it away. Others stay.
template_mark_tags :: proc(tags: string, reject: bool) -> string {
	out := make([dynamic]string, 0, 8, context.temp_allocator)
	for tag in strings.split(tags, ";", context.temp_allocator) {
		if t := strings.trim_space(tag); t != TAG_REJECTED && t != "" {
			append(&out, t)
		}
	}
	if reject {
		append(&out, TAG_REJECTED)
	}
	return strings.join(out[:], ";", context.temp_allocator)
}
