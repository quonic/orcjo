package orcjo

// Providers: where job machines (VMs or containers) come from. The daemon (orcjo.odin) decides
// what to make, keep and destroy; a provider only carries those decisions out on one kind of
// infrastructure. See docs/providers.md for how to add one.
//
// A provider type is a Provider_Type value: a name, a config reader and a set of procedures.
// Each [provider.NAME] section of the config makes one Provider of the type its `type =` names,
// and each pool names the provider its machines come from.
//
// Rules every provider type follows:
//   - OrcJo keeps no database. A machine's ownership and job state live in a tag string
//     (model.odin: vm_tags, warm_tags) that the provider stores with the machine and returns
//     unchanged from list. Store it however the platform allows (PVE tags, libvirt metadata,
//     container labels); OrcJo never asks a provider to interpret it.
//   - A machine is named by an id that is unique within the provider and stable for its life.
//   - Every procedure may be called from several threads at once; new_id and create are only
//     called under one lock per daemon (new_id need not reserve the id).
//   - Results (strings, slices) are allocated with context.temp_allocator; the caller frees it.
//   - Errors are returned as messages ("" means success), ready to log.

import "core:crypto"
import "core:encoding/ini"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"

// Machine is one machine a provider lists.
Machine :: struct {
	id:       string, // unique within the provider, stable for the machine's life
	node:     string, // the cluster node or host it lives on ("" if the provider has one host)
	status:   string, // "running" or "stopped"; anything else counts as not running
	uptime:   i64, // seconds since it started (0 when stopped)
	tags:     string, // OrcJo's tag string as given to create or set_tags; "" if it has none
	template: bool, // a template: never treated as a job machine
	mem:      i64, // bytes of memory it has when running, for placement and max_memory (0 if unknown)
}

// Node is a place a provider can run machines, for placement: a clone goes to the node with
// the most free memory among those that have one of the pool's templates.
Node :: struct {
	name:   string,
	online: bool,
	mem:    i64, // bytes in use
	maxmem: i64, // bytes in all
}

// Template is what a pool clones machines from, as written in the pool's `templates` list.
Template :: struct {
	node: string, // where the template lives ("" if anywhere)
	id:   string, // provider-specific: a PVE VMID, a libvirt domain, an image reference
}

Machine_Status :: struct {
	status: string, // as Machine.status
	uptime: i64,
}

// Create_Request: everything create needs to make one machine.
Create_Request :: struct {
	template:    Template,
	id:          string, // from new_id
	pool:        string, // the OrcJo pool it is for (for naming)
	tags:        string, // store with the machine; list must return it unchanged
	description: string, // free text for people (may be ignored)
}

Provider :: struct {
	name: string, // NAME of [provider.NAME]
	type: ^Provider_Type,
	data: rawptr, // the provider's own state, made by open
	max_memory: i64, // bytes OrcJo's machines may use on each node or host (memory.odin); 0 = any
}

Provider_Type :: struct {
	name:            string, // the `type =` value
	template_syntax: string, // how a template is written, for config errors ("node:vmid")
	// shared_kernel: machines are containers on the host's kernel, a weaker wall than a VM. The
	// config then only accepts Linux pools that name the repositories they trust.
	shared_kernel:   bool,
	// fields: the settings open reads, besides type, for the web interface's form and for warnings
	// about settings that don't exist.
	fields:          []Config_Field,

	// open reads the provider's config section and returns its state (allocated with
	// context.allocator, kept for the life of the process). It must not contact the platform.
	open:            proc(s: Provider_Section) -> (data: rawptr, err: string),
	// parse_template parses one entry of a pool's `templates` list.
	parse_template:  proc(s: string) -> (t: Template, ok: bool),

	// list returns every machine the provider can see. OrcJo picks out its own by their tags,
	// so returning machines that are not OrcJo's is fine; templates must be marked as such.
	list:            proc(p: ^Provider) -> (machines: []Machine, err: string),
	// nodes returns the places machines can run, for placement. Optional (nil): every template
	// is then equally good, and the first in the pool's list is used.
	nodes:           proc(p: ^Provider) -> (nodes: []Node, err: string),
	// memory_each says what every machine has, if that is a setting of the provider rather than of
	// the template. Optional: without it, list fills in Machine.mem, for templates too.
	memory_each:     proc(p: ^Provider) -> i64,
	// new_id chooses the id for the next machine.
	new_id:          proc(p: ^Provider, pool: string) -> (id: string, err: string),
	// create makes a stopped machine from a template, already carrying req.tags. On failure it
	// removes whatever it made: a machine without tags would never be cleaned up.
	create:          proc(p: ^Provider, req: Create_Request) -> (err: string),
	start:           proc(p: ^Provider, node, id: string) -> (err: string),
	// stop powers the machine off at once (no clean shutdown needed).
	stop:            proc(p: ^Provider, node, id: string) -> (err: string),
	// destroy removes a stopped machine and its disks.
	destroy:         proc(p: ^Provider, node, id: string) -> (err: string),
	// status reads one machine's state directly (list may lag behind).
	status:          proc(p: ^Provider, node, id: string) -> (st: Machine_Status, err: string),
	// set_tags replaces a machine's tags (and description, if not "") while it runs. Optional:
	// without it the provider's pools can't have warm machines, which a job re-tags.
	set_tags:        proc(p: ^Provider, node, id, tags, description: string) -> (err: string),
	// agent_ping says whether the machine's agent (QEMU guest agent, container runtime) answers.
	agent_ping:      proc(p: ^Provider, node, id: string) -> bool,
	// write_file writes a whole file inside the running machine (the mailbox, model.odin).
	write_file:      proc(p: ^Provider, node, id, path, content: string) -> (err: string),
	// has_address says whether a running machine has a network address that reaches further than its
	// own link, as its agent sees it. Without one its runner can't reach Forgejo, so OrcJo gives it no
	// job. Optional.
	has_address:     proc(p: ^Provider, node, id: string) -> (has: bool, err: string),
	// logs returns the end of what the machine wrote about its job, some 4 KB, for people
	// (machine_log.odin). It may take a while, but must come to an end. Optional.
	logs:            proc(p: ^Provider, node, id: string, kind: Os_Kind) -> (text, err: string),

	// Building templates (builds.odin). Optional (nil): the provider's templates are then built
	// some other way, such as the scripts in templates/.
	//
	// build_check says why this provider can't build a definition, or "". It is asked when the
	// configuration is read, and must not contact the platform. Optional.
	build_check:     proc(p: ^Provider, def: Definition) -> (err: string),
	// build makes one template and returns its id. It runs in a thread of its own and may take
	// long. It writes what it does with build_log, gives up when build_stopped says so, and names
	// the machine it builds on with build_machine before it makes it. That machine carries
	// build_tags until the template is finished and build_trial has tested it; only then does it get template_tags, which is
	// what makes pools use it. On failure build removes what it made.
	build:           proc(p: ^Provider, b: ^Build) -> (id: string, err: string),
	// remove_template removes a template nothing is made from any more. With build.
	remove_template: proc(p: ^Provider, node, id: string) -> (err: string),
	// mark_template sets a finished template aside (rejected), or takes that back: from then on list
	// gives it with TAG_REJECTED, or without. tags is its tag string, changed so. With build.
	mark_template:   proc(p: ^Provider, node, id, tags: string, rejected: bool) -> (err: string),

	// For orcjo --check (check.odin), which has already listed the machines and the nodes. Neither may
	// change anything. Optional.
	//
	// check notes what else is wrong with the provider's setup: rights, storages. defs are the
	// definitions it builds templates for.
	check:           proc(p: ^Provider, defs: []Definition, c: ^Checks),
	// check_template says whether machines can be made from a template, and notes why not. listed:
	// list has it. Without it, a template is good if it is listed.
	check_template:  proc(p: ^Provider, t: Template, listed: bool, c: ^Checks) -> bool,
	// forget removes the files that the provider keeps on OrcJo's own disk, once the check is done.
	forget:          proc(p: ^Provider),
}

// provider_types: every provider type OrcJo knows. Add new ones here.
provider_types := [?]^Provider_Type{&proxmox_provider, &podman_provider, &libvirt_provider}

provider_type_by_name :: proc(name: string) -> (^Provider_Type, bool) {
	for t in provider_types {
		if t.name == name {
			return t, true
		}
	}
	return nil, false
}

provider_type_names :: proc() -> string {
	names := make([dynamic]string, 0, len(provider_types), context.temp_allocator)
	for t in provider_types {
		append(&names, t.name)
	}
	return strings.join(names[:], ", ", context.temp_allocator)
}

// Agent_Interface: a network interface as the QEMU guest agent's guest-network-get-interfaces has it.
Agent_Interface :: struct {
	name:      string,
	addresses: []struct {
		address: string `json:"ip-address"`,
	} `json:"ip-addresses"`,
}

// agent_has_address: whether one of the interfaces has an address that is neither the machine's own
// (loopback) nor one that it gave itself for want of a better one (link-local).
agent_has_address :: proc(interfaces: []Agent_Interface) -> bool {
	for i in interfaces {
		for a in i.addresses {
			switch {
			case a.address == "", a.address == "::1", strings.has_prefix(a.address, "127."):
			case strings.has_prefix(a.address, "169.254."), strings.has_prefix(a.address, "fe80:"):
			case: return true
			}
		}
	}
	return false
}

// supports_warm: whether a provider's pools may keep warm machines.
supports_warm :: proc(p: ^Provider) -> bool {
	return p.type.set_tags != nil
}

// random_machine_id is a new_id for platforms where machines are named, not numbered.
random_machine_id :: proc(p: ^Provider, pool: string) -> (id: string, err: string) {
	r: [4]u8
	crypto.rand_bytes(r[:])
	return vm_name(pool, fmt.tprintf("%02x%02x%02x%02x", r[0], r[1], r[2], r[3])), ""
}

// provider_nodes lists the provider's nodes. A provider without placement has one without a name, as
// its templates have none either, so pick_template takes the pool's first template.
provider_nodes :: proc(p: ^Provider) -> (nodes: []Node, err: string) {
	if p.type.nodes != nil {
		return p.type.nodes(p)
	}
	nodes = make([]Node, 1, context.temp_allocator)
	nodes[0].online = true
	return
}

// Provider_Section gives a provider type's open its [provider.NAME] config section.
Provider_Section :: struct {
	section: string, // "provider.NAME"
	name:    string, // NAME
	m:       ini.Map,
	getenv:  proc(key: string) -> string,
}

// section_get returns a value with its trailing comment stripped, or def.
section_get :: proc(s: Provider_Section, key: string, def := "") -> string {
	return ini_get(s.m, s.section, key, def)
}

// section_list returns a comma-separated value as a list (allocated with context.allocator).
section_list :: proc(s: Provider_Section, key: string) -> []string {
	return split_list(section_get(s, key))
}

section_int :: proc(s: Provider_Section, key: string, def: int) -> (int, string) {
	return ini_get_int(s.m, s.section, key, def)
}

// section_secret reads a secret from KEY_env (an environment variable) or KEY_file (a file).
section_secret :: proc(s: Provider_Section, key: string) -> (string, string) {
	return ini_secret(s.m, s.section, key, s.getenv)
}

ini_get :: proc(m: ini.Map, section, key: string, def := "") -> string {
	if s, ok := m[section]; ok {
		if v, ok2 := s[key]; ok2 {
			return strip_comment(v)
		}
	}
	return def
}

ini_get_int :: proc(m: ini.Map, section, key: string, def: int) -> (int, string) {
	v := ini_get(m, section, key)
	if v == "" {
		return def, ""
	}
	n, ok := strconv.parse_int(v)
	if !ok || n < 0 {
		return 0, fmt.tprintf("config: [%s] %s: not a non-negative integer: %q", section, key, v)
	}
	return n, ""
}

// ini_secret reads a secret from the variable or file that KEY_env or KEY_file names. The errors
// repeat only what can be the name of a variable: someone may have put the secret itself there.
ini_secret :: proc(m: ini.Map, section, key: string, getenv: proc(key: string) -> string) -> (string, string) {
	if name := ini_get(m, section, fmt.tprintf("%s_env", key)); name != "" {
		for c, i in name {
			switch c {
			case 'a' ..= 'z', 'A' ..= 'Z', '_':
			case '0' ..= '9':
				if i > 0 {
					continue
				}
				fallthrough
			case:
				return "", fmt.tprintf("config: [%s] %s_env must be the name of an environment variable, not the secret itself", section, key)
			}
		}
		v := strings.trim_space(getenv(name))
		if v == "" {
			return "", fmt.tprintf("config: [%s] %s_env: environment variable %s is empty", section, key, name)
		}
		return v, ""
	}
	if path := ini_get(m, section, fmt.tprintf("%s_file", key)); path != "" {
		data, rerr := os.read_entire_file_from_path(path, context.allocator)
		if rerr != nil {
			return "", fmt.tprintf("config: [%s] %s_file: cannot read the file it names: %v", section, key, rerr)
		}
		v := strings.trim_space(string(data))
		if v == "" {
			return "", fmt.tprintf("config: [%s] %s_file: the file it names is empty", section, key)
		}
		return v, ""
	}
	return "", fmt.tprintf("config: [%s] needs %s_env or %s_file", section, key, key)
}
