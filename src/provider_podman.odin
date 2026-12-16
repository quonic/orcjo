package orcjo

// The Podman provider: one container per job, over the libpod REST API (Podman >= 4).
//
// [provider.NAME]
// type = podman
// url = ssh://HOST/run/user/1001/podman/podman.sock   a socket on another host, through ssh, or
//       unix:///run/user/1001/podman/podman.sock      a local one
// ssh_config = /etc/orcjo/ssh_config                  optional ssh_config file (ssh -F)
// memory = 4g                                         limits for each container
// cpus = 2
// pids = 4096
//
// Templates are image references; the image must already be on the host (images/build.sh).
// Machines are containers, named orcjo-<pool>-<random>. OrcJo's tag string is a label. Labels
// can't change after a container is made, so there are no warm containers; a cold one starts in
// about a second anyway. Containers share the host's kernel, so a pool must say which
// repositories it trusts (Provider_Type.shared_kernel).

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

podman_provider := Provider_Type {
	name            = "podman",
	template_syntax = "an image reference",
	shared_kernel   = true,
	open            = pod_open,
	parse_template  = pod_parse_template,
	list            = pod_list,
	new_id          = pod_new_id,
	create          = pod_create,
	start           = pod_start,
	stop            = pod_stop,
	destroy         = pod_destroy,
	status          = pod_status,
	agent_ping      = pod_ping,
	write_file      = pod_write_file,
}

POD_LABEL_TAGS :: "orcjo.tags"
POD_LABEL_DESCRIPTION :: "orcjo.description"

Podman :: struct {
	socket:    string, // local socket path, or "" to use the tunnel
	tunnel:    Ssh_Tunnel,
	memory:    i64, // bytes
	cpus:      f64,
	pids:      int,
	transport: proc(req: Http_Request) -> (Http_Response, string), // http_do; tests replace it
}

Pod_Container :: struct {
	Names:     []string,
	State:     string, // created | running | exited | ...
	StartedAt: i64, // unix time
	Labels:    map[string]string,
}

@(private = "file")
pod_of :: proc(p: ^Provider) -> ^Podman {
	return (^Podman)(p.data)
}

pod_open :: proc(s: Provider_Section) -> (data: rawptr, err: string) {
	pod := new(Podman)
	pod.transport = http_do
	url := section_get(s, "url")
	switch {
	case strings.has_prefix(url, "unix:///"):
		pod.socket = strings.clone(url[len("unix://"):])
	case strings.has_prefix(url, "ssh://"):
		rest := url[len("ssh://"):]
		slash := strings.index_byte(rest, '/')
		// The remote path goes into ssh -L, where ':' separates.
		if slash <= 0 || slash == len(rest) - 1 || strings.contains(rest[slash:], ":") {
			return nil, fmt.tprintf("config: [%s] url: expected ssh://[user@]host[:port]/path/to/podman.sock, got %q", s.section, url)
		}
		pod.tunnel.destination = strings.clone(url[:len("ssh://") + slash])
		pod.tunnel.remote = strings.clone(rest[slash:])
		pod.tunnel.config = strings.clone(section_get(s, "ssh_config"))
	case:
		return nil, fmt.tprintf("config: [%s] url must be ssh://host/path/to/podman.sock or unix:///path/to/podman.sock", s.section)
	}
	ok: bool
	if pod.memory, ok = parse_size(section_get(s, "memory", "4g")); !ok || pod.memory <= 0 {
		return nil, fmt.tprintf("config: [%s] memory: expected a size such as 512m or 4g", s.section)
	}
	if pod.cpus, ok = strconv.parse_f64(section_get(s, "cpus", "2")); !ok || !(pod.cpus >= 0.01 && pod.cpus <= 1024) {
		return nil, fmt.tprintf("config: [%s] cpus: expected a number such as 2 or 0.5", s.section)
	}
	if pod.pids, err = section_int(s, "pids", 4096); err != "" {return nil, err}
	if pod.pids == 0 {
		return nil, fmt.tprintf("config: [%s] pids must be at least 1", s.section)
	}
	return pod, ""
}

// parse_size reads a byte count with an optional k, m, g or t suffix (powers of 1024).
parse_size :: proc(s: string) -> (n: i64, ok: bool) {
	if s == "" {
		return 0, false
	}
	digits := s[:len(s) - 1]
	shift: uint
	switch s[len(s) - 1] {
	case 'k', 'K': shift = 10
	case 'm', 'M': shift = 20
	case 'g', 'G': shift = 30
	case 't', 'T': shift = 40
	case: digits = s
	}
	n, ok = strconv.parse_i64_of_base(digits, 10)
	if !ok || n < 0 || n > max(i64) >> shift {
		return 0, false
	}
	return n << shift, true
}

pod_parse_template :: proc(s: string) -> (t: Template, ok: bool) {
	return Template{id = s}, s != ""
}

// pod_request sends one request to the libpod API. ok lists the HTTP statuses that mean success.
@(private = "file")
pod_request :: proc(p: ^Provider, method, path: string, ok: []int, body: []u8 = nil, content_type := "", timeout := 60) -> (resp: Http_Response, err: string) {
	pod := pod_of(p)
	socket := pod.socket
	if socket == "" {
		if socket, err = tunnel_socket(&pod.tunnel); err != "" {
			return
		}
	}
	headers := make([dynamic]string, 0, 1, context.temp_allocator)
	if content_type != "" {
		append(&headers, fmt.tprintf("Content-Type: %s", content_type))
	}
	req := Http_Request {
		method      = method,
		url         = fmt.tprintf("http://podman/v4.0.0/libpod/%s", path),
		headers     = headers[:],
		body        = body,
		unix_socket = socket,
		timeout     = timeout,
	}
	if resp, err = pod.transport(req); err != "" {
		return
	}
	for status in ok {
		if resp.status == status {
			return
		}
	}
	Msg :: struct {
		message: string,
	}
	m: Msg
	text := truncate(string(resp.body), 200)
	if json.unmarshal(resp.body, &m, allocator = context.temp_allocator) == nil && m.message != "" {
		text = m.message
	}
	return resp, fmt.tprintf("podman %s %s: HTTP %d: %s", method, path, resp.status, text)
}

@(private = "file")
pod_path :: proc(id, rest: string) -> string {
	return fmt.tprintf("containers/%s%s", url_escape_string(id), rest)
}

// pod_containers lists the containers that match a filter, whatever their state.
@(private = "file")
pod_containers :: proc(p: ^Provider, filter, value: string) -> (cs: []Pod_Container, err: string) {
	filters := make(map[string][]string, 1, context.temp_allocator)
	values := [1]string{value}
	filters[filter] = values[:]
	data, merr := json.marshal(filters, allocator = context.temp_allocator)
	if merr != nil {
		return nil, "podman: marshal filters"
	}
	resp: Http_Response
	path := fmt.tprintf("containers/json?all=true&filters=%s", url_escape_string(string(data)))
	// The main loop waits for this: give up early on a host that does not answer.
	if resp, err = pod_request(p, "GET", path, {200}, timeout = 15); err != "" {
		return
	}
	if jerr := json.unmarshal(resp.body, &cs, allocator = context.temp_allocator); jerr != nil {
		return nil, fmt.tprintf("podman: listing containers: bad JSON (%v)", jerr)
	}
	return
}

pod_machines :: proc(cs: []Pod_Container, now_unix: i64) -> []Machine {
	out := make([dynamic]Machine, 0, len(cs), context.temp_allocator)
	for c in cs {
		if len(c.Names) == 0 {
			continue
		}
		m := Machine{id = c.Names[0], status = c.State, tags = c.Labels[POD_LABEL_TAGS]}
		switch c.State {
		case "running":
			m.uptime = max(0, now_unix - c.StartedAt)
		case "created", "configured", "initialized", "exited", "stopped", "dead":
			m.status = "stopped"
		}
		append(&out, m)
	}
	return out[:]
}

pod_list :: proc(p: ^Provider) -> (machines: []Machine, err: string) {
	cs: []Pod_Container
	if cs, err = pod_containers(p, "label", POD_LABEL_TAGS); err != "" {
		return
	}
	return pod_machines(cs, time.time_to_unix(time.now())), ""
}

pod_status :: proc(p: ^Provider, node, id: string) -> (st: Machine_Status, err: string) {
	cs: []Pod_Container
	// The name filter is a regular expression; ids only have [a-z0-9-].
	if cs, err = pod_containers(p, "name", fmt.tprintf("^%s$", id)); err != "" {
		return
	}
	ms := pod_machines(cs, time.time_to_unix(time.now()))
	if len(ms) == 0 {
		return {}, fmt.tprintf("podman: no container %s", id)
	}
	return Machine_Status{status = ms[0].status, uptime = ms[0].uptime}, ""
}

pod_new_id :: proc(p: ^Provider, pool: string) -> (id: string, err: string) {
	r: [4]u8
	crypto.rand_bytes(r[:])
	return vm_name(pool, fmt.tprintf("%02x%02x%02x%02x", r[0], r[1], r[2], r[3])), ""
}

pod_create_body :: proc(pod: ^Podman, req: Create_Request) -> (body: []u8, ok: bool) {
	Limits :: struct {
		memory: struct {
			limit, swap: i64, // swap is memory + swap: equal means no swap
		},
		cpu:    struct {
			quota:  i64,
			period: u64,
		},
		pids:   struct {
			limit: int,
		},
	}
	Spec :: struct {
		name, hostname, image: string,
		init:                  bool, // an init process reaps what jobs leave behind
		no_new_privileges:     bool,
		labels:                map[string]string,
		resource_limits:       Limits,
	}
	s := Spec{name = req.id, hostname = req.id, image = req.template.id, init = true, no_new_privileges = true}
	s.labels = make(map[string]string, 2, context.temp_allocator)
	s.labels[POD_LABEL_TAGS] = req.tags
	s.labels[POD_LABEL_DESCRIPTION] = req.description
	s.resource_limits.memory = {pod.memory, pod.memory}
	s.resource_limits.cpu = {i64(pod.cpus * 100_000), 100_000}
	s.resource_limits.pids.limit = pod.pids
	data, err := json.marshal(s, allocator = context.temp_allocator)
	return data, err == nil
}

pod_create :: proc(p: ^Provider, req: Create_Request) -> (err: string) {
	body, ok := pod_create_body(pod_of(p), req)
	if !ok {
		return "podman: marshal container"
	}
	_, err = pod_request(p, "POST", "containers/create", {201}, body, "application/json")
	return
}

pod_start :: proc(p: ^Provider, node, id: string) -> (err: string) {
	_, err = pod_request(p, "POST", pod_path(id, "/start"), {204, 304}) // 304: already running
	return
}

pod_stop :: proc(p: ^Provider, node, id: string) -> (err: string) {
	_, err = pod_request(p, "POST", pod_path(id, "/stop?timeout=0"), {204, 304}) // 304: already stopped
	return
}

pod_destroy :: proc(p: ^Provider, node, id: string) -> (err: string) {
	_, err = pod_request(p, "DELETE", pod_path(id, "?force=true&v=true&timeout=0"), {200, 204, 404}) // 404: already gone
	return
}

pod_ping :: proc(p: ^Provider, node, id: string) -> bool {
	st, err := pod_status(p, node, id)
	return err == "" && st.status == "running"
}

// pod_write_file uploads a tar archive with one file, which Podman unpacks in the container.
pod_write_file :: proc(p: ^Provider, node, id, path, content: string) -> (err: string) {
	slash := strings.last_index_byte(path, '/')
	if slash <= 0 || slash == len(path) - 1 {
		return fmt.tprintf("podman: not an absolute file path: %q", path)
	}
	archive, ok := tar_one_file(path[slash + 1:], transmute([]u8)content, time.time_to_unix(time.now()))
	if !ok {
		return fmt.tprintf("podman: file name too long: %q", path)
	}
	target := pod_path(id, fmt.tprintf("/archive?path=%s", url_escape_string(path[:slash])))
	_, err = pod_request(p, "PUT", target, {200}, archive, "application/x-tar")
	return
}

// tar_one_file makes a ustar archive with one regular file, mode 0600, owned by root.
tar_one_file :: proc(name: string, content: []u8, mtime: i64, allocator := context.temp_allocator) -> (archive: []u8, ok: bool) {
	if name == "" || len(name) > 100 {
		return nil, false
	}
	BLOCK :: 512
	padded := (len(content) + BLOCK - 1) / BLOCK * BLOCK
	out := make([]u8, BLOCK + padded + 2 * BLOCK, allocator) // header, content, two zero blocks
	h := out[:BLOCK]
	copy(h[0:], name)
	copy(h[100:], "0000600\x00") // mode
	copy(h[108:], "0000000\x00") // uid
	copy(h[116:], "0000000\x00") // gid
	copy(h[124:], fmt.tprintf("%011o\x00", len(content)))
	copy(h[136:], fmt.tprintf("%011o\x00", mtime))
	copy(h[148:], "        ") // the checksum counts itself as spaces
	h[156] = '0' // regular file
	copy(h[257:], "ustar\x0000")
	sum := 0
	for b in h {
		sum += int(b)
	}
	copy(h[148:], fmt.tprintf("%06o\x00 ", sum))
	copy(out[BLOCK:], content)
	return out, true
}
