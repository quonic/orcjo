package orcjo

// Proxmox VE API client: the calls OrcJo needs to run job VMs as linked clones and to hand them
// work through the QEMU guest agent. Everything is allocated with context.temp_allocator.
//
// Any cluster node's API serves the whole cluster, so the client takes several endpoints. A
// request goes to the one that last answered; if that one is unreachable or answers 5xx, the
// request moves on to the next, and the client remembers the one that answered.

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:log"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

Pve :: struct {
	bases:     []string, // https://host:8006/api2/json, one per endpoint, in config order
	auth:      string, // "Authorization: PVEAPIToken=user@realm!id=secret"
	resolve:   []string, // curl RESOLVE pins for any of the hosts
	current:   ^int, // index in bases of the endpoint that last answered (shared by threads; atomic)
	body_max:  int, // the most bytes of an answer to take; 0 = any
	transport: proc(req: Http_Request) -> (Http_Response, string), // http_do; tests replace it
}

Pve_Envelope :: struct($T: typeid) {
	data: T,
}

Pve_Vm :: struct {
	vmid:     int,
	name:     string,
	node:     string,
	type:     string, // qemu | lxc
	status:   string, // running | stopped
	tags:     string, // "a;b;c"
	template: int,
	pool:     string,
	uptime:   i64,
	maxmem:   i64,
}

Pve_Node :: struct {
	node:   string,
	status: string, // online | offline
	mem:    i64,
	maxmem: i64,
	cpu:    f64,
	maxcpu: int,
}

Pve_Task_Status :: struct {
	status:     string, // running | stopped
	exitstatus: string, // "OK" or an error message
}

Pve_Vm_Status :: struct {
	status:    string,
	uptime:    i64,
	diskwrite: Maybe(i64), // bytes since it started
}

pve_make :: proc(urls: []string, token_id, token_secret: string, resolve: []string, allocator := context.allocator) -> Pve {
	bases := make([]string, len(urls), allocator)
	for u, i in urls {
		bases[i] = strings.concatenate({strings.trim_right(u, "/"), "/api2/json"}, allocator)
	}
	return Pve {
		bases = bases,
		auth = fmt.aprintf("Authorization: PVEAPIToken=%s=%s", token_id, token_secret, allocator = allocator),
		resolve = resolve,
		current = new(int, allocator),
		transport = http_do,
	}
}

// pve_fail_over: whether a failed attempt may be repeated on the next endpoint. A 5xx is the
// node's API failing, and a transport error that sent nothing (no connection, TLS failure) never
// reached it. Only a GET is repeated after a transport error midway (a timeout, a dropped
// connection), since the node may have acted on a write. A call to a guest agent that isn't up yet
// is a 500 too, and that is the VM's answer, not the node's.
pve_fail_over :: proc(method, path: string, resp: Http_Response, transport_err: string) -> bool {
	if transport_err != "" {
		return !resp.sent || method == "GET"
	}
	return resp.status >= 500 && !(resp.status == 500 && strings.contains(path, "/agent/"))
}

// pve_request sends one request and returns the raw response body (2xx only).
pve_request :: proc(p: Pve, method, path: string, form: ..Kv) -> (body: []u8, err: string) {
	if len(form) == 0 {
		return pve_send(p, method, path, "", "", nil)
	}
	enc := form_encode(form)
	if method == "GET" || method == "DELETE" {
		return pve_send(p, method, path, fmt.tprintf("?%s", enc), "", nil)
	}
	return pve_send(p, method, path, "", "application/x-www-form-urlencoded", transmute([]u8)enc)
}

// pve_send sends one request with a body as it is, to the endpoint that answers.
pve_send :: proc(p: Pve, method, path, query, content_type: string, req_body: []u8) -> (body: []u8, err: string) {
	headers := make([dynamic]string, 0, 2, context.temp_allocator)
	append(&headers, p.auth)
	if content_type != "" {
		append(&headers, fmt.tprintf("Content-Type: %s", content_type))
	}
	n := len(p.bases)
	start := sync.atomic_load(p.current) % n
	answer_err := "" // the first error a node answered with (more telling than a later "can't connect")
	for k in 0 ..< n {
		i := (start + k) % n
		url := fmt.tprintf("%s/%s%s", p.bases[i], path, query)
		resp, herr := p.transport({method = method, url = url, headers = headers[:], body = req_body, resolve = p.resolve, body_max = p.body_max})
		if herr != "" {
			err = herr
		} else if resp.status < 200 || resp.status > 299 {
			err = fmt.tprintf("PVE %s %s on %s: HTTP %d: %s", method, path, pve_host(p.bases[i]), resp.status, pve_message(resp.body))
		} else {
			err = ""
		}
		if err == "" || !pve_fail_over(method, path, resp, herr) || k == n - 1 {
			if i != start && (herr == "" && resp.status < 500) {
				// This endpoint answered after the remembered one failed: use it from now on.
				if sync.atomic_compare_exchange_strong(p.current, start, i) == start {
					log.warnf("proxmox: %s failed; using %s", pve_host(p.bases[start]), pve_host(p.bases[i]))
				}
			}
			if err != "" {
				return nil, answer_err if answer_err != "" && herr != "" else err
			}
			return resp.body, ""
		}
		if herr == "" && answer_err == "" {
			answer_err = err
		}
		log.debugf("proxmox: %s; trying %s", err, pve_host(p.bases[(i + 1) % n]))
	}
	unreachable()
}

// pve_host: the host:port of an endpoint base URL, for log messages.
pve_host :: proc(base: string) -> string {
	_, _, rest := strings.partition(base, "://")
	host, _, _ := strings.partition(rest, "/")
	return host
}

// pve_call sends one request and unmarshals the "data" member into out (if out is not nil).
pve_call :: proc(p: Pve, method, path: string, out: ^$T, form: ..Kv) -> (err: string) {
	body: []u8
	if body, err = pve_request(p, method, path, ..form); err != "" {
		return
	}
	if out != nil {
		env: Pve_Envelope(T)
		if jerr := json.unmarshal(body, &env, allocator = context.temp_allocator); jerr != nil {
			return fmt.tprintf("PVE %s %s: bad JSON (%v): %s", method, path, jerr, truncate(string(body), 200))
		}
		out^ = env.data
	}
	return ""
}

@(private = "file")
pve_message :: proc(body: []u8) -> string {
	Msg :: struct {
		message: string,
	}
	m: Msg
	if json.unmarshal(body, &m, allocator = context.temp_allocator) == nil && m.message != "" {
		return strings.trim_space(m.message)
	}
	return truncate(string(body), 200)
}

pve_vms :: proc(p: Pve) -> (vms: []Pve_Vm, err: string) {
	err = pve_call(p, "GET", "cluster/resources", &vms, {"type", "vm"})
	return
}

pve_nodes :: proc(p: Pve) -> (nodes: []Pve_Node, err: string) {
	err = pve_call(p, "GET", "cluster/resources", &nodes, {"type", "node"})
	return
}

pve_nextid :: proc(p: Pve) -> (id: int, err: string) {
	s: string // PVE returns the id as a JSON string
	if err = pve_call(p, "GET", "cluster/nextid", &s); err != "" {
		return
	}
	v, ok := strconv.parse_int(s)
	if !ok {
		return 0, fmt.tprintf("PVE nextid: unexpected %q", s)
	}
	return v, ""
}

// pve_task_path: where to ask about a task. It is the node in the UPID ("UPID:NODE:..."), which need
// not be the one that the call named: an upload for another node is a task of the node that took it.
pve_task_path :: proc(node, upid: string) -> string {
	node := node
	if parts := strings.split_n(upid, ":", 3, context.temp_allocator); len(parts) == 3 && parts[0] == "UPID" && parts[1] != "" {
		node = parts[1]
	}
	return fmt.tprintf("nodes/%s/tasks/%s", url_escape_string(node), url_escape_string(upid))
}

pve_task_wait :: proc(p: Pve, node, upid: string, timeout: time.Duration) -> (err: string) {
	deadline := time.time_add(time.now(), timeout)
	path := fmt.tprintf("%s/status", pve_task_path(node, upid))
	for {
		st: Pve_Task_Status
		if err = pve_call(p, "GET", path, &st); err != "" {
			return
		}
		if st.status == "stopped" {
			if st.exitstatus == "OK" {
				return ""
			}
			return fmt.tprintf("PVE task %s failed: %s", upid, st.exitstatus)
		}
		if time.diff(time.now(), deadline) < 0 {
			return fmt.tprintf("PVE task %s: timeout", upid)
		}
		time.sleep(time.Second)
	}
}

// pve_run calls an endpoint that returns a task UPID, and waits for the task.
pve_run :: proc(p: Pve, method, node, path: string, timeout: time.Duration, form: ..Kv) -> (err: string) {
	body: []u8
	if body, err = pve_request(p, method, path, ..form); err != "" {
		return
	}
	// {"data": "UPID:..."}, or {"data": null} when the call finished synchronously.
	v, jerr := json.parse(body, allocator = context.temp_allocator)
	if jerr != .None {
		return fmt.tprintf("PVE %s %s: bad JSON: %s", method, path, truncate(string(body), 200))
	}
	if obj, ok := v.(json.Object); ok {
		if upid, is_str := obj["data"].(json.String); is_str && upid != "" {
			return pve_task_wait(p, node, string(upid), timeout)
		}
	}
	return ""
}

pve_clone :: proc(p: Pve, node: string, template, newid: int, name, pool, description: string) -> string {
	return pve_run(p, "POST", node, fmt.tprintf("nodes/%s/qemu/%d/clone", node, template), 5 * time.Minute,
		{"newid", fmt.tprint(newid)}, {"name", name}, {"full", "0"}, {"pool", pool}, {"description", description})
}

pve_set_config :: proc(p: Pve, node: string, vmid: int, kvs: ..Kv) -> string {
	return pve_call(p, "PUT", fmt.tprintf("nodes/%s/qemu/%d/config", node, vmid), cast(^int)nil, ..kvs)
}

pve_start :: proc(p: Pve, node: string, vmid: int) -> string {
	return pve_run(p, "POST", node, fmt.tprintf("nodes/%s/qemu/%d/status/start", node, vmid), 2 * time.Minute)
}

pve_stop :: proc(p: Pve, node: string, vmid: int) -> string {
	return pve_run(p, "POST", node, fmt.tprintf("nodes/%s/qemu/%d/status/stop", node, vmid), 2 * time.Minute)
}

pve_destroy :: proc(p: Pve, node: string, vmid: int) -> string {
	return pve_run(p, "DELETE", node, fmt.tprintf("nodes/%s/qemu/%d", node, vmid), 5 * time.Minute,
		{"purge", "1"}, {"destroy-unreferenced-disks", "1"})
}

pve_vm_status :: proc(p: Pve, node: string, vmid: int) -> (st: Pve_Vm_Status, err: string) {
	err = pve_call(p, "GET", fmt.tprintf("nodes/%s/qemu/%d/status/current", node, vmid), &st)
	return
}

pve_agent_ping :: proc(p: Pve, node: string, vmid: int) -> bool {
	return pve_call(p, "POST", fmt.tprintf("nodes/%s/qemu/%d/agent/ping", node, vmid), cast(^int)nil) == ""
}

pve_agent_file_write :: proc(p: Pve, node: string, vmid: int, file, content: string) -> string {
	return pve_call(p, "POST", fmt.tprintf("nodes/%s/qemu/%d/agent/file-write", node, vmid), cast(^int)nil,
		{"file", file}, {"content", content})
}

truncate :: proc(s: string, n: int) -> string {
	return s if len(s) <= n else s[:n]
}

// ---- The Proxmox VE provider ----
//
// [provider.NAME]
// type = proxmox
// url = https://pve1.example.com:8006/, ...   any cluster nodes' API endpoints, tried in order
// token_id_env / token_id_file                 user@realm!tokenname
// token_secret_env / token_secret_file
// resolve = host:port:address, ...             optional curl RESOLVE pins
// pool = orcjo                                 PVE resource pool for OrcJo's VMs (must exist)
//
// Templates are node:vmid (linked clones are node-local, so one template per node). Machines are
// VMs, named by VMID; OrcJo's tag string is the VM's PVE tags.

proxmox_provider := Provider_Type {
	name            = "proxmox",
	template_syntax = "node:vmid",
	fields          = {
		{key = "url", title = "Addresses", required = true, help = "Of the API, such as https://pve1.example.com:8006/. Several with commas between: the next is tried when one does not answer."},
		{key = "token_id_env", title = "Token ID: environment variable", help = "The name of the variable that holds it (user@realm!tokenname)."},
		{key = "token_id_file", title = "Token ID: file", help = "Or the path of a file on the server that holds it."},
		{key = "token_secret_env", title = "Token secret: environment variable", help = "The name of the variable that holds it, never the secret itself."},
		{key = "token_secret_file", title = "Token secret: file", help = "Or the path of a file on the server that holds it."},
		{key = "pool", title = "Resource pool", default = "orcjo", help = "The Proxmox resource pool for OrcJo's machines. It must exist."},
		MAX_MEMORY_FIELD,
		{key = "resolve", title = "Fixed addresses", help = "For host names that DNS does not know: host:port:address, with commas between."},
		{key = "build_storage", title = "Storage for builds", help = "Only to build templates: a storage that allows ISO images and import content, such as local. OrcJo puts the cloud images there and removes them again, so best give it one of its own."},
		{key = "template_ids", title = "VMIDs for templates", help = "Only to build templates: the range new templates get their VMIDs from, such as 9300-9399."},
	},
	open            = pve_open,
	parse_template  = pve_parse_template,
	list            = pve_list,
	nodes           = pve_list_nodes,
	new_id          = pve_new_id,
	create          = pve_create,
	start           = pve_provider_start,
	stop            = pve_provider_stop,
	destroy         = pve_provider_destroy,
	status          = pve_provider_status,
	set_tags        = pve_set_tags,
	agent_ping      = pve_provider_ping,
	write_file      = pve_write_file,
	has_address     = pve_has_address,
	logs            = pve_logs,
	build_check     = pve_build_check,
	build           = pve_build,
	mark_template   = proc(p: ^Provider, node, id, tags: string, rejected: bool) -> string {return pve_set_tags(p, node, id, tags, "")},
	remove_template = pve_provider_destroy,
	check           = pve_check,
	check_template  = pve_check_template,
}

Pve_Provider :: struct {
	using api:     Pve,
	pool:          string, // PVE resource pool
	build_storage: string, // where a build's seed ISO and cloud images go; "" if it builds none
	template_ids:  [2]int, // the first and the last VMID for new templates; 0 if it builds none
	macs_failed:   bool, // the log says already that clones keep the addresses PVE makes up (atomic)
}

pve_of :: proc(p: ^Provider) -> ^Pve_Provider {
	return (^Pve_Provider)(p.data)
}

api_of :: proc(p: ^Provider) -> Pve {
	return pve_of(p).api
}

vmid_of :: proc(id: string) -> (int, string) {
	v, ok := strconv.parse_int(id)
	if !ok || v <= 0 {
		return 0, fmt.tprintf("proxmox: not a VMID: %q", id)
	}
	return v, ""
}

pve_open :: proc(s: Provider_Section) -> (data: rawptr, err: string) {
	urls := section_list(s, "url")
	if len(urls) == 0 {
		return nil, fmt.tprintf("config: [%s] url is required", s.section)
	}
	for u in urls {
		if !strings.has_prefix(u, "https://") && !strings.has_prefix(u, "http://") {
			return nil, fmt.tprintf("config: [%s] url: not an http(s) URL: %q", s.section, u)
		}
	}
	token_id, token_secret: string
	if token_id, err = section_secret(s, "token_id"); err != "" {return}
	if token_secret, err = section_secret(s, "token_secret"); err != "" {return}
	pp := new(Pve_Provider)
	pp.api = pve_make(urls, token_id, token_secret, section_list(s, "resolve"))
	pp.pool = strings.clone(section_get(s, "pool", "orcjo"))
	pp.build_storage = strings.clone(section_get(s, "build_storage"))
	if !pve_plain(pp.build_storage) && pp.build_storage != "" {
		return nil, fmt.tprintf("config: [%s] build_storage: not a storage's name: %q", s.section, pp.build_storage)
	}
	if ids := section_get(s, "template_ids"); ids != "" {
		first, _, last := strings.partition(ids, "-")
		lo, lok := strconv.parse_int(strings.trim_space(first), 10)
		hi, hok := strconv.parse_int(strings.trim_space(last), 10)
		if !lok || !hok || lo < 100 || hi < lo || hi > 999_999_999 {
			return nil, fmt.tprintf("config: [%s] template_ids: expected a range of VMIDs such as 9300-9399, got %q", s.section, ids)
		}
		pp.template_ids = {lo, hi}
	}
	return pp, ""
}

pve_parse_template :: proc(s: string) -> (t: Template, ok: bool) {
	node, _, id := strings.partition(s, ":")
	if _, vok := strconv.parse_int(id); node == "" || !vok {
		return {}, false
	}
	return Template{node = node, id = id}, true
}

// pve_machines maps PVE's VM list to machines: QEMU VMs only (containers are not OrcJo's). pool
// is OrcJo's resource pool: a build's VM there has no tags for a moment (see pve_build), and is
// then known by its name.
pve_machines :: proc(vms: []Pve_Vm, pool := "") -> []Machine {
	out := make([dynamic]Machine, 0, len(vms), context.temp_allocator)
	for vm in vms {
		if vm.type != "qemu" {
			continue
		}
		tags := vm.tags
		if tags == "" && pool != "" && vm.pool == pool && vm.template == 0 && strings.has_prefix(vm.name, PVE_BUILD_NAME) {
			tags = TAG_BUILD
		}
		append(&out, Machine {
			id = fmt.tprint(vm.vmid),
			node = vm.node,
			status = vm.status,
			uptime = vm.uptime,
			tags = tags,
			template = vm.template != 0,
			mem = vm.maxmem,
		})
	}
	return out[:]
}

pve_list :: proc(p: ^Provider) -> (machines: []Machine, err: string) {
	vms: []Pve_Vm
	if vms, err = pve_vms(api_of(p)); err != "" {
		return
	}
	return pve_machines(vms, pve_of(p).pool), ""
}

pve_list_nodes :: proc(p: ^Provider) -> (nodes: []Node, err: string) {
	pn: []Pve_Node
	if pn, err = pve_nodes(api_of(p)); err != "" {
		return
	}
	out := make([]Node, len(pn), context.temp_allocator)
	for n, i in pn {
		out[i] = Node{name = n.node, online = n.status == "online", mem = n.mem, maxmem = n.maxmem}
	}
	return out, ""
}

pve_new_id :: proc(p: ^Provider, pool: string) -> (id: string, err: string) {
	v: int
	if v, err = pve_nextid(api_of(p)); err != "" {
		return
	}
	return fmt.tprint(v), ""
}

// pve_mac is the MAC address of a VM's network card netN. It follows from the VMID, and PVE hands out
// the lowest free VMID, so one clone after another uses the same few addresses. With an address that
// PVE makes up, each clone takes a new lease from the DHCP server, which holds it for a day or so
// after the clone is gone: on a busy day the server runs out of them.
//
// No two VMs of a cluster get the same one: VMIDs have 30 bits, and there are at most 32 cards.
// The other 11 bits are the cluster's (seed), since another one on the same network has the same VMIDs.
pve_mac :: proc(seed: string, vmid, card: int) -> string {
	v := (u64(hash.fnv64a(transmute([]u8)seed)) & 0x7ff) << 35 | u64(card & 0x1f) << 30 | u64(vmid) & 0x3fff_ffff
	// The first byte's low bits are 10: an address of one card, given out locally.
	return fmt.tprintf("%02X:%02X:%02X:%02X:%02X:%02X", (v >> 40) << 2 | 2, v >> 32 & 0xff, v >> 24 & 0xff, v >> 16 & 0xff, v >> 8 & 0xff, v & 0xff)
}

// pve_net_with_mac puts a MAC address into a network card's setting ("virtio=AA:...,bridge=vmbr0"),
// in place of the one it has. ok is false if it has none.
pve_net_with_mac :: proc(net, mac: string) -> (out: string, ok: bool) {
	parts := strings.split(net, ",", context.temp_allocator)
	for &part in parts {
		key, _, value := strings.partition(part, "=")
		if len(value) == 17 && strings.count(value, ":") == 5 {
			part = fmt.tprintf("%s=%s", key, mac)
			ok = true
		}
	}
	return strings.join(parts, ",", context.temp_allocator), ok
}

// pve_set_macs gives a new clone's network cards the addresses that go with its VMID (pve_mac).
@(private = "file")
pve_set_macs :: proc(p: Pve, node: string, vmid: int) -> (err: string) {
	config: json.Object
	if err = pve_call(p, "GET", fmt.tprintf("nodes/%s/qemu/%d/config", url_escape_string(node), vmid), &config); err != "" {
		return
	}
	nets := make([dynamic]Kv, 0, 2, context.temp_allocator)
	for key, value in config {
		card := strconv.parse_int(strings.trim_prefix(key, "net"), 10) or_continue
		text := value.(json.String) or_continue
		if !strings.has_prefix(key, "net") || card < 0 || card > 31 {
			continue
		}
		if net, ok := pve_net_with_mac(text, pve_mac(pve_host(p.bases[0]), vmid, card)); ok {
			append(&nets, Kv{key, net})
		}
	}
	if len(nets) == 0 {
		return ""
	}
	return pve_set_config(p, node, vmid, ..nets[:])
}

// pve_create: linked clone, then tags, then MAC addresses. A clone that failed halfway, or could not
// be tagged, is destroyed here: untagged, nothing else would ever remove it.
pve_create :: proc(p: ^Provider, req: Create_Request) -> (err: string) {
	pp := pve_of(p)
	vmid, tvmid: int
	if vmid, err = vmid_of(req.id); err != "" {return}
	if tvmid, err = vmid_of(req.template.id); err != "" {return}
	node := req.template.node
	if err = pve_clone(pp.api, node, tvmid, vmid, vm_name(req.pool, req.id), pp.pool, req.description); err != "" {
		if _, serr := pve_vm_status(pp.api, node, vmid); serr == "" {
			if derr := pve_destroy(pp.api, node, vmid); derr != "" {
				err = fmt.tprintf("%s; removing the partial clone %d: %s", err, vmid, derr)
			}
		}
		return
	}
	if err = pve_set_config(pp.api, node, vmid, {"tags", req.tags}); err != "" {
		if derr := pve_destroy(pp.api, node, vmid); derr != "" {
			err = fmt.tprintf("%s; removing the untagged clone %d: %s", err, vmid, derr)
		}
		return
	}
	// The clone works without this too, so a token that lacks the right to do it is no reason to fail.
	if merr := pve_set_macs(pp.api, node, vmid); merr != "" && !sync.atomic_exchange(&pp.macs_failed, true) {
		log.warnf("%s: VM %d keeps the MAC address that Proxmox made up, so each new VM takes another DHCP lease (this is said once): %s", p.name, vmid, merr)
	}
	return
}

pve_provider_start :: proc(p: ^Provider, node, id: string) -> string {
	vmid, err := vmid_of(id)
	return err if err != "" else pve_start(api_of(p), node, vmid)
}

pve_provider_stop :: proc(p: ^Provider, node, id: string) -> string {
	vmid, err := vmid_of(id)
	return err if err != "" else pve_stop(api_of(p), node, vmid)
}

pve_provider_destroy :: proc(p: ^Provider, node, id: string) -> string {
	vmid, err := vmid_of(id)
	return err if err != "" else pve_destroy(api_of(p), node, vmid)
}

pve_provider_status :: proc(p: ^Provider, node, id: string) -> (st: Machine_Status, err: string) {
	vmid: int
	if vmid, err = vmid_of(id); err != "" {return}
	s: Pve_Vm_Status
	if s, err = pve_vm_status(api_of(p), node, vmid); err != "" {return}
	return Machine_Status{status = s.status, uptime = s.uptime}, ""
}

pve_set_tags :: proc(p: ^Provider, node, id, tags, description: string) -> string {
	vmid, err := vmid_of(id)
	if err != "" {
		return err
	}
	if description != "" {
		return pve_set_config(api_of(p), node, vmid, {"tags", tags}, {"description", description})
	}
	return pve_set_config(api_of(p), node, vmid, {"tags", tags})
}

pve_provider_ping :: proc(p: ^Provider, node, id: string) -> bool {
	vmid, err := vmid_of(id)
	return err == "" && pve_agent_ping(api_of(p), node, vmid)
}

pve_write_file :: proc(p: ^Provider, node, id, path, content: string) -> string {
	vmid, err := vmid_of(id)
	return err if err != "" else pve_agent_file_write(api_of(p), node, vmid, path, content)
}

pve_has_address :: proc(p: ^Provider, node, id: string) -> (has: bool, err: string) {
	vmid: int
	if vmid, err = vmid_of(id); err != "" {return}
	Interfaces :: struct {
		result: []Agent_Interface,
	}
	got: Interfaces
	if err = pve_call(api_of(p), "GET", fmt.tprintf("nodes/%s/qemu/%d/agent/network-get-interfaces", node, vmid), &got); err != "" {
		return
	}
	if len(got.result) == 0 {
		return false, "the guest agent lists no network interfaces"
	}
	return agent_has_address(got.result), ""
}

pve_logs :: proc(p: ^Provider, node, id: string, kind: Os_Kind) -> (text, err: string) {
	vmid: int
	if vmid, err = vmid_of(id); err != "" {return}
	b: Build // nothing stops it but the time
	api := api_of(p)
	api.body_max = 1 << 20 // a job may have put its own agent there
	out, _, ran, eerr := pve_guest_exec(api, &b, node, vmid, machine_log_command(kind), MACHINE_LOG_TIMEOUT)
	return machine_log_result(p, node, id, out, ran, eerr)
}

// ---- orcjo --check ----

// What OrcJo's token needs, see docs/providers.md.
@(rodata)
PVE_JOB_RIGHTS := [?]string{"VM.Allocate", "VM.Audit", "VM.Clone", "VM.Config.Options", "VM.PowerMgmt", "VM.GuestAgent.Audit", "VM.GuestAgent.FileWrite"}
@(rodata)
PVE_BUILD_RIGHTS := [?]string{"VM.Config.Disk", "VM.Config.CDROM", "VM.Config.CPU", "VM.Config.Memory", "VM.Config.Network", "VM.Config.HWType", "VM.Config.Cloudinit", "VM.GuestAgent.Unrestricted"}

// pve_missing lists the rights that the token does not have on a path.
@(private = "file")
pve_missing :: proc(p: Pve, path: string, rights: ..string) -> (missing: []string, err: string) {
	have: map[string]map[string]int // path -> right -> 1
	if err = pve_call(p, "GET", "access/permissions", &have, {"path", path}); err != "" {
		return
	}
	out := make([dynamic]string, 0, len(rights), context.temp_allocator)
	for r in rights {
		if have[path][r] == 0 {
			append(&out, r)
		}
	}
	return out[:], ""
}

// pve_check_rights notes the rights that are missing on a path, with what they are for.
@(private = "file")
pve_check_rights :: proc(p: ^Provider, c: ^Checks, level: Check_Level, path, purpose: string, rights: ..string) -> (good: bool) {
	missing, err := pve_missing(pve_of(p).api, path, ..rights)
	what := fmt.tprintf("provider %s, rights", p.name)
	switch {
	case err != "":
		check_note(c, .Warning, what, "the token's rights on %s can't be read: %s", path, err)
	case len(missing) > 0:
		check_note(c, level, what, "the token lacks %s on %s, %s", strings.join(missing, ", ", context.temp_allocator), path, purpose)
	case:
		return true
	}
	return false
}

@(private = "file")
pve_check :: proc(p: ^Provider, defs: []Definition, c: ^Checks) {
	pp := pve_of(p)
	what := fmt.tprintf("provider %s", p.name)
	pool := fmt.tprintf("/pool/%s", pp.pool)
	Pool :: struct {
		poolid: string,
	}
	have: Pool
	// HTTP 403: the token may not read it (Pool.Audit), which no job needs. Its rights there say enough.
	if err := pve_call(pp.api, "GET", fmt.tprintf("pools/%s", url_escape_string(pp.pool)), &have); err != "" && !strings.contains(err, "HTTP 403") {
		check_note(c, .Failed, what, "the resource pool %s can't be read: %s. Make it, or change `pool`", pp.pool, err)
		return
	}
	good := pve_check_rights(p, c, .Failed, pool, "which every job needs", ..PVE_JOB_RIGHTS[:])
	if len(defs) == 0 {
		good &= pve_check_rights(p, c, .Warning, pool, "to read what a machine that failed wrote last", "VM.GuestAgent.Unrestricted")
		good &= pve_check_rights(p, c, .Warning, pool, "to let new VMs use the DHCP leases of earlier ones", "VM.Config.Network")
	}
	if good {
		check_note(c, .Ok, fmt.tprintf("provider %s, rights", p.name), "the token has those that jobs need")
	}
	if len(defs) == 0 {
		return
	}

	// Builds.
	nodes, nerr := p.type.nodes(p)
	if nerr != "" {
		check_note(c, .Failed, what, "the nodes can't be listed: %s", nerr)
		return
	}
	good = pve_check_rights(p, c, .Failed, pool, "to build templates", ..PVE_BUILD_RIGHTS[:])
	good &= pve_check_rights(p, c, .Failed, fmt.tprintf("/storage/%s", pp.build_storage), "to build templates", "Datastore.AllocateTemplate", "Datastore.Audit", "Datastore.Allocate")
	good &= pve_check_rights(p, c, .Failed, "/nodes", "to build templates", "Sys.AccessNetwork")
	seen := make(map[string]bool, 8, context.temp_allocator)
	for def in defs {
		if def.base.windows && !seen["windows"] {
			seen["windows"] = true
			good &= pve_check_rights(p, c, .Failed, pool, "to build Windows templates", "VM.Console")
		}
		if path := fmt.tprintf("/storage/%s", def.storage); !seen[path] {
			seen[path] = true
			good &= pve_check_rights(p, c, .Failed, path, "where the templates' disks go", "Datastore.AllocateSpace")
		}
		for node in def.nodes {
			builds := fmt.tprintf("provider %s, builds on %s", p.name, node)
			if known, online := node_state(nodes, node); !known {
				check_note(c, .Failed, builds, "there is no such node. Change `nodes` of template.%s", def.name)
				good = false
			} else if !online {
				check_note(c, .Warning, builds, "not checked: the node is not online")
				good = false
			} else {
				good &= pve_check_storage(p, c, node, def, &seen)
			}
		}
	}
	if good {
		check_note(c, .Ok, fmt.tprintf("provider %s, builds", p.name), "the token has the rights, and the storages are there")
	}
}

// pve_check_storage: whether a node has what the build of a definition needs there.
@(private = "file")
pve_check_storage :: proc(p: ^Provider, c: ^Checks, node: string, def: Definition, seen: ^map[string]bool) -> (good: bool) {
	pp := pve_of(p)
	what := fmt.tprintf("provider %s, builds on %s", p.name, node)
	Storage :: struct {
		storage, content: string,
		active:           int,
	}
	list: []Storage
	if err := pve_call(pp.api, "GET", fmt.tprintf("nodes/%s/storage", url_escape_string(node)), &list); err != "" {
		check_note(c, .Failed, what, "the node's storages can't be listed: %s", err)
		return false
	}
	good = true
	need :: proc(c: ^Checks, what: string, list: []Storage, name: string, contents: ..string) -> bool {
		for s in list {
			if s.storage != name {
				continue
			}
			if s.active == 0 {
				check_note(c, .Failed, what, "storage %s is not active", name)
				return false
			}
			for content in contents {
				allowed := false
				for a in strings.split(s.content, ",", context.temp_allocator) {
					allowed |= a == content
				}
				if !allowed {
					check_note(c, .Failed, what, "storage %s does not allow the content type %q", name, content)
					return false
				}
			}
			return true
		}
		check_note(c, .Failed, what, "there is no storage %s, or the token can't see it", name)
		return false
	}
	if key := fmt.tprintf("%s\n%s", node, pp.build_storage); !seen[key] {
		seen[key] = true
		good &= need(c, what, list, pp.build_storage, "iso", "import")
	}
	if key := fmt.tprintf("%s\n%s", node, def.storage); def.storage != pp.build_storage && !seen[key] {
		seen[key] = true
		good &= need(c, what, list, def.storage, "images")
	}
	if good && def.base.windows {
		volumes: []Pve_Volume
		iso := fmt.tprintf("%s:iso/%s", pp.build_storage, def.iso)
		err := pve_call(pp.api, "GET", fmt.tprintf("nodes/%s/storage/%s/content", url_escape_string(node), url_escape_string(pp.build_storage)), &volumes, {"content", "iso"})
		there := false
		for v in volumes {
			there |= v.volid == iso
		}
		if !there {
			check_note(c, .Failed, what, "the Windows ISO %s is not on storage %s%s", def.iso, pp.build_storage, fmt.tprintf(": %s", err) if err != "" else "")
			return false
		}
	}
	return good
}

// pve_check_template: a clone's disks go where the template's are, and it uses the same network.
@(private = "file")
pve_check_template :: proc(p: ^Provider, t: Template, listed: bool, c: ^Checks) -> (good: bool) {
	api := pve_of(p).api
	what := fmt.tprintf("provider %s, template %s%s", p.name, t.id, on_node(t.node))
	if !listed {
		check_note(c, .Failed, what, "there is no such template, or the token can't see it. Build it, or change the pool's `templates`")
		return false
	}
	config: json.Object
	if err := pve_call(api, "GET", fmt.tprintf("nodes/%s/qemu/%s/config", url_escape_string(t.node), t.id), &config); err != "" {
		check_note(c, .Failed, what, "its settings can't be read: %s", err)
		return false
	}
	// Without it a job still gets a machine, but the node may be a full one.
	pve_check_rights(p, c, .Warning, fmt.tprintf("/nodes/%s", t.node), "to choose the node with the most free memory", "Sys.Audit")
	good = true
	seen := make(map[string]bool, 4, context.temp_allocator)
	for key, value in config {
		text := value.(json.String) or_continue
		// A clone gets a cloud-init drive of its own, but shares the image in a CD drive.
		if pve_is_disk(key) && (!strings.contains(text, "media=cdrom") || strings.contains(text, "cloudinit")) {
			storage, colon, _ := strings.partition(text, ":")
			if path := fmt.tprintf("/storage/%s", storage); colon != "" && !seen[path] {
				seen[path] = true
				good &= pve_check_rights(p, c, .Failed, path, fmt.tprintf("for the disks of template %s's clones", t.id), "Datastore.AllocateSpace")
			}
		}
		if strings.has_prefix(key, "net") {
			bridge := between(strings.concatenate({text, ","}, context.temp_allocator), "bridge=", ",")
			// A bridge of the node's own. One of the SDN has a path with its zone in it.
			if path := fmt.tprintf("/sdn/zones/localnetwork/%s", bridge); strings.has_prefix(bridge, "vmbr") && !seen[path] {
				seen[path] = true
				pve_check_rights(p, c, .Warning, path, fmt.tprintf("for the network of template %s's clones", t.id), "SDN.Use")
			}
		}
	}
	return good
}

// pve_is_disk: whether a VM's setting names a disk: scsi0, virtio1, efidisk0.
@(private = "file")
pve_is_disk :: proc(key: string) -> bool {
	kind := strings.trim_right(key, "0123456789")
	switch kind {
	case "scsi", "virtio", "sata", "ide", "efidisk", "tpmstate":
		return kind != key
	}
	return false
}
