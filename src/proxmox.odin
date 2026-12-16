package orcjo

// Proxmox VE API client: the calls OrcJo needs to run job VMs as linked clones and to hand them
// work through the QEMU guest agent. Everything is allocated with context.temp_allocator.
//
// Any cluster node's API serves the whole cluster, so the client takes several endpoints. A
// request goes to the one that last answered; if that one is unreachable or answers 5xx, the
// request moves on to the next, and the client remembers the one that answered.

import "core:encoding/json"
import "core:fmt"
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
	status: string,
	uptime: i64,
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
// connection), since the node may have acted on a write.
pve_fail_over :: proc(method: string, resp: Http_Response, transport_err: string) -> bool {
	if transport_err != "" {
		return !resp.sent || method == "GET"
	}
	return resp.status >= 500
}

// pve_request sends one request and returns the raw response body (2xx only).
pve_request :: proc(p: Pve, method, path: string, form: ..Kv) -> (body: []u8, err: string) {
	headers := make([dynamic]string, 0, 2, context.temp_allocator)
	append(&headers, p.auth)
	req_body: []u8
	query := ""
	if len(form) > 0 {
		enc := form_encode(form)
		if method == "GET" || method == "DELETE" {
			query = fmt.tprintf("?%s", enc)
		} else {
			append(&headers, "Content-Type: application/x-www-form-urlencoded")
			req_body = transmute([]u8)enc
		}
	}
	n := len(p.bases)
	start := sync.atomic_load(p.current) % n
	answer_err := "" // the first error a node answered with (more telling than a later "can't connect")
	for k in 0 ..< n {
		i := (start + k) % n
		url := fmt.tprintf("%s/%s%s", p.bases[i], path, query)
		resp, herr := p.transport({method = method, url = url, headers = headers[:], body = req_body, resolve = p.resolve})
		if herr != "" {
			err = herr
		} else if resp.status < 200 || resp.status > 299 {
			err = fmt.tprintf("PVE %s %s on %s: HTTP %d: %s", method, path, pve_host(p.bases[i]), resp.status, pve_message(resp.body))
		} else {
			err = ""
		}
		if err == "" || !pve_fail_over(method, resp, herr) || k == n - 1 {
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

pve_task_wait :: proc(p: Pve, node, upid: string, timeout: time.Duration) -> (err: string) {
	deadline := time.time_add(time.now(), timeout)
	path := fmt.tprintf("nodes/%s/tasks/%s/status", node, url_escape_string(upid))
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
