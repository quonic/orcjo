package orcjo

// Memory limits of providers (`max_memory`): how much memory OrcJo's machines may use on each node
// or host of a provider, over all its pools. A machine counts with what its template gives it, from
// the moment it is chosen until it is gone; one that is switched off uses none. Template builds
// count too.
//
// What no longer fits waits. A job or a build that waits goes before warm machines: no new ones are
// made where it could run, and idle ones give way when that makes the room it needs.

import "core:fmt"
import "core:slice"
import "core:strings"

// Mem_Place is what a limit is for: a node of a provider, or the host of one without nodes.
Mem_Place :: struct {
	provider: int, // index in Config.providers
	node:     string,
}

// Mem_Need: a machine of `need` bytes could run at place, but does not fit there now.
Mem_Need :: struct {
	place: Mem_Place,
	need:  i64,
}

// Making is a machine that a launch or a refill is making, from the moment its template is chosen:
// the provider does not list it yet, or lists it as stopped.
Making :: struct {
	provider: int,
	node:     string, // heap
	mem:      i64,
	handle:   string, // the job (heap), or "" for a warm machine
	machine:  string, // the machine's key once it is known (heap), or ""
}

// making_begin notes a machine that is about to be made. The caller holds d.mu.
making_begin :: proc(d: ^Daemon, provider: int, node: string, mem: i64, handle := "", machine := "") -> ^Making {
	m := new(Making)
	m^ = {provider, strings.clone(node), mem, strings.clone(handle), strings.clone(machine)}
	append(&d.making, m)
	return m
}

// making_end: the machine is in the provider's list now, or it never came to be. The caller holds d.mu.
making_end :: proc(d: ^Daemon, m: ^Making) {
	for x, i in d.making {
		if x == m {
			unordered_remove(&d.making, i)
			break
		}
	}
	delete(m.node)
	delete(m.handle)
	delete(m.machine)
	free(m)
}

// making_now copies what is being made, template builds included, with the temp allocator. Take it
// before listing machines: then what is missing in the list has not ended, or is gone for good. A
// warm machine or a build whose id gets known between the two counts twice, for one tick: something
// may wait a poll longer, but the limit holds. The caller holds d.mu.
making_now :: proc(d: ^Daemon) -> []Making {
	out := make([dynamic]Making, 0, len(d.making) + len(d.builds), context.temp_allocator)
	for m in d.making {
		append(&out, Making{m.provider, strings.clone(m.node, context.temp_allocator), m.mem, strings.clone(m.handle, context.temp_allocator), strings.clone(m.machine, context.temp_allocator)})
	}
	for b in d.builds {
		append(&out, Making{provider = b.provider, node = b.node, mem = build_memory(&d.cfg.providers[b.provider], b.def), machine = machine_key(d, b.provider, b.trial if b.trial != "" else b.machine) if b.machine != "" else ""}) // never both at once
	}
	return out[:]
}

// machine_memory: the bytes a machine or a template's clone uses when it runs; 0 if unknown.
machine_memory :: proc(pr: ^Provider, mem: i64) -> i64 {
	if mem == 0 && pr.type.memory_each != nil {
		return pr.type.memory_each(pr)
	}
	return mem
}

template_memory :: proc(pr: ^Provider, tpl: Template, machines: []Machine) -> i64 {
	for m in machines {
		if m.id == tpl.id && m.node == tpl.node {
			return machine_memory(pr, m.mem)
		}
	}
	return machine_memory(pr, 0)
}

// build_memory: what a template build uses. Nothing limits a build on Podman; it counts as a container.
build_memory :: proc(pr: ^Provider, def: Definition) -> i64 {
	if pr.type.memory_each != nil {
		return pr.type.memory_each(pr)
	}
	return i64(WIN_BUILD_MEMORY if def.base.windows else LINUX_BUILD_MEMORY) << 20
}

// memory_used adds up what OrcJo's machines use at each place of the providers with a limit.
memory_used :: proc(d: ^Daemon, tp: []Tick_Provider, making: []Making) -> map[Mem_Place]i64 {
	used := make(map[Mem_Place]i64, 8, context.temp_allocator)
	listed := make([]bool, len(making), context.temp_allocator)
	for &pr, pi in d.cfg.providers {
		if pr.max_memory == 0 || !tp[pi].ok {
			continue
		}
		for m in tp[pi].machines {
			o, owned := listed_owned(d, &d.view, m, pi)
			// A clone has no tags for a moment, or still its template's: what makes it counts instead.
			if m.template || !(owned || has_build_tag(m.tags)) {
				continue
			}
			mem := machine_memory(&pr, m.mem) if m.mem > 0 || o.template == "" else template_memory(&pr, {node = m.node, id = o.template}, tp[pi].machines)
			key := machine_key(d, pi, m.id)
			// A list may lag: a warm machine that was started a moment ago can still be listed as
			// stopped, and without its memory. One that did stop is replaced anyway.
			active := m.status != "stopped" || o.warm
			for mk, i in making {
				// A kept machine has the handle of its job too, and is not the one that a new launch makes.
				if mk.provider == pi && (mk.machine == key || (owned && !o.warm && !o.kept && mk.handle != "" && mk.handle == o.handle)) {
					listed[i] = true
					active = true // it is about to start
					mem = mk.mem if mem == 0 else mem
				}
			}
			if active {
				used[{pi, m.node}] += mem
			}
		}
		for mk, i in making {
			if mk.provider == pi && !listed[i] {
				used[{pi, mk.node}] += mk.mem
			}
		}
	}
	return used
}

// memory_fits: whether OrcJo may use `need` bytes more at a place.
memory_fits :: proc(d: ^Daemon, place: Mem_Place, need: i64) -> bool {
	limit := d.cfg.providers[place.provider].max_memory
	return limit == 0 || d.view.memory[place] + need <= limit
}

memory_take :: proc(d: ^Daemon, place: Mem_Place, need: i64) {
	if d.cfg.providers[place.provider].max_memory > 0 {
		d.view.memory[place] += need
	}
}

// memory_short says why a machine of n.need bytes does not fit.
memory_short :: proc(d: ^Daemon, n: Mem_Need) -> string {
	pr := &d.cfg.providers[n.place.provider]
	if n.need > pr.max_memory {
		return fmt.tprintf("it needs %s of memory, and OrcJo may use %s%s", gib_text(n.need), gib_text(pr.max_memory), on_node(n.place.node))
	}
	return fmt.tprintf("it needs %s of memory, and OrcJo's machines use %s of the %s they may%s", gib_text(n.need), gib_text(d.view.memory[n.place]), gib_text(pr.max_memory), on_node(n.place.node))
}

// memory_want: something waits for room at one of these places. Those too small for it don't count.
memory_want :: proc(d: ^Daemon, needs: []Mem_Need) {
	could := make([dynamic]Mem_Need, 0, len(needs), context.temp_allocator)
	for n in needs {
		if n.need <= d.cfg.providers[n.place.provider].max_memory {
			append(&could, n)
		}
	}
	if len(could) > 0 {
		append(&d.view.memory_wants, could[:])
	}
}

// memory_wanted: whether a job or a build waits for room at place.
memory_wanted :: proc(d: ^Daemon, place: Mem_Place) -> bool {
	for want in d.view.memory_wants {
		for n in want {
			if n.place == place {
				return true
			}
		}
	}
	return false
}

// warm_give_way destroys idle warm machines where that makes enough room for what waits. The next
// tick places it: jobs and builds come before new warm machines.
warm_give_way :: proc(d: ^Daemon, warm: ^map[string][dynamic]Owned_Vm, tp: []Tick_Provider) {
	for want in d.view.memory_wants {
		for n in want {
			pr := &d.cfg.providers[n.place.provider]
			idle: i64
			for _, list in warm {
				for o in list {
					if o.provider == n.place.provider && o.node == n.place.node {
						idle += owned_memory(pr, o, tp)
					}
				}
			}
			over := d.view.memory[n.place] + n.need - pr.max_memory
			if over > idle {
				continue
			}
			// Pools are in order of priority: the last one gives way first.
			#reverse for p in d.cfg.pools {
				list, found := &warm[p.name]
				if !found || p.provider != n.place.provider {
					continue
				}
				#reverse for o, i in list {
					if over <= 0 {
						break
					}
					mem := owned_memory(pr, o, tp)
					if o.node != n.place.node || mem == 0 {
						continue
					}
					destroy_warm(d, o, "its memory is needed")
					ordered_remove(list, i)
					over -= mem
					d.view.memory[n.place] -= mem
				}
			}
			d.view.memory[n.place] += n.need // so the next one that waits does not count on the same room
			break
		}
	}
}

@(private = "file")
owned_memory :: proc(pr: ^Provider, o: Owned_Vm, tp: []Tick_Provider) -> i64 {
	return template_memory(pr, {node = o.node, id = o.id}, tp[o.provider].machines)
}

// gib_text writes a size as people set it: "48 GiB", "1.5 GiB", "512 MiB".
gib_text :: proc(bytes: i64) -> string {
	if bytes != 0 && bytes < 1 << 30 {
		return fmt.tprintf("%d MiB", bytes >> 20)
	}
	if bytes % (1 << 30) == 0 {
		return fmt.tprintf("%d GiB", bytes >> 30)
	}
	return fmt.tprintf("%.1f GiB", f64(bytes) / (1 << 30))
}

// memory_text tells the web interface how full a provider is; "" without a limit.
memory_text :: proc(d: ^Daemon, provider: int) -> string {
	limit := d.cfg.providers[provider].max_memory
	if limit == 0 {
		return ""
	}
	nodes := make([dynamic]string, 0, 4, context.temp_allocator)
	for place in d.view.memory {
		if place.provider == provider {
			append(&nodes, place.node)
		}
	}
	slice.sort(nodes[:])
	parts := make([dynamic]string, 0, 4, context.temp_allocator)
	for node in nodes {
		used := gib_text(d.view.memory[{provider, node}])
		append(&parts, fmt.tprintf("%s on %s", used, node) if node != "" else used)
	}
	return fmt.tprintf("%s of %s", strings.join(parts[:], ", ", context.temp_allocator) if len(parts) > 0 else "0 GiB", gib_text(limit))
}
