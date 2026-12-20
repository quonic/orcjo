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
// Templates are image references; the image must already be on the host (images/build.sh). An
// image whose orcjo.tags label holds template tags is listed as a template, and a pool can name
// its definition (`templates = @name`).
// Machines are containers, named orcjo-<pool>-<random>. OrcJo's tag string is a label. Labels
// can't change after a container is made, so there are no warm containers; a cold one starts in
// about a second anyway. Containers share the host's kernel, so a pool must say which
// repositories it trusts (Provider_Type.shared_kernel).

import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "core:time"

podman_provider := Provider_Type {
	name            = "podman",
	template_syntax = "an image reference",
	shared_kernel   = true,
	fields          = {
		{key = "url", title = "Address", required = true, help = "Such as ssh://host/run/user/1001/podman/podman.sock or unix:///path/to/podman.sock"},
		SSH_CONFIG_FIELD,
		{key = "memory", title = "Memory for each container", default = "4g"},
		MAX_MEMORY_FIELD,
		{key = "cpus", title = "Processors for each container", default = "2"},
		{key = "pids", title = "Most processes in a container", default = "4096"},
	},
	open            = pod_open,
	parse_template  = pod_parse_template,
	list            = pod_list,
	memory_each     = proc(p: ^Provider) -> i64 {return pod_of(p).memory},
	new_id          = random_machine_id,
	create          = pod_create,
	start           = pod_start,
	stop            = pod_stop,
	destroy         = pod_destroy,
	status          = pod_status,
	agent_ping      = pod_ping,
	write_file      = pod_write_file,
	logs            = pod_logs,
	build           = pod_build,
	build_check     = pod_build_check,
	remove_template = pod_remove_image,
	mark_template   = pod_mark_image,
	check_template  = pod_check_template,
	forget          = proc(p: ^Provider) {host_socket_forget(&(^Podman)(p.data).socket)},
}

POD_LABEL_TAGS :: "orcjo.tags"
POD_LABEL_DESCRIPTION :: "orcjo.description"

Podman :: struct {
	socket:    Host_Socket,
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

Pod_Image :: struct {
	RepoTags: []string, // none for an image that a newer build took the name from
	Labels:   map[string]string,
}

@(private = "file")
pod_of :: proc(p: ^Provider) -> ^Podman {
	return (^Podman)(p.data)
}

pod_open :: proc(s: Provider_Section) -> (data: rawptr, err: string) {
	pod := new(Podman)
	pod.transport = http_do
	if err = host_socket_open(&pod.socket, s, "podman.sock"); err != "" {return nil, err}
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
pod_request :: proc(p: ^Provider, method, path: string, ok: []int, body: []u8 = nil, content_type := "", timeout := 60, body_max := 0) -> (resp: Http_Response, err: string) {
	pod := pod_of(p)
	socket: string
	if socket, err = host_socket_path(&pod.socket); err != "" {
		return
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
		body_max    = body_max,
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

// An image's labels never change, so what OrcJo thinks of a template is in its names: while a build
// tests it, its only name ends in POD_UNTESTED, and one that was set aside has a second name that ends
// in POD_REJECTED.
POD_UNTESTED :: ".untested"
POD_REJECTED :: ".rejected"

// pod_templates maps images to templates, one for each name an image has.
pod_templates :: proc(images: []Pod_Image) -> []Machine {
	out := make([dynamic]Machine, 0, len(images), context.temp_allocator)
	for image in images {
		tags := image.Labels[POD_LABEL_TAGS]
		if !has_template_tag(tags) {
			continue
		}
		for name in image.RepoTags {
			if strings.has_suffix(name, POD_UNTESTED) || strings.has_suffix(name, POD_REJECTED) {
				continue
			}
			rejected := false
			for other in image.RepoTags {
				rejected |= strings.has_suffix(other, POD_REJECTED) && strings.trim_suffix(other, POD_REJECTED) == name
			}
			append(&out, Machine{id = name, status = "stopped", tags = template_mark_tags(tags, true) if rejected else tags, template = true})
		}
	}
	return out[:]
}

// pod_images lists the images that carry OrcJo's label.
pod_images :: proc(p: ^Provider) -> (images: []Pod_Image, err: string) {
	resp: Http_Response
	path := fmt.tprintf("images/json?filters=%s", url_escape_string(fmt.tprintf(`{{"label":["%s"]}}`, POD_LABEL_TAGS)))
	if resp, err = pod_request(p, "GET", path, {200}, timeout = 15); err != "" {
		return
	}
	if jerr := json.unmarshal(resp.body, &images, allocator = context.temp_allocator); jerr != nil {
		return nil, fmt.tprintf("podman: listing images: bad JSON (%v)", jerr)
	}
	return
}

// pod_list: the containers, then the images that are templates.
pod_list :: proc(p: ^Provider) -> (machines: []Machine, err: string) {
	cs: []Pod_Container
	if cs, err = pod_containers(p, "label", POD_LABEL_TAGS); err != "" {
		return
	}
	images: []Pod_Image
	if images, err = pod_images(p); err != "" {
		return
	}
	containers := pod_machines(cs, time.time_to_unix(time.now()))
	templates := pod_templates(images)
	out := make([]Machine, len(containers) + len(templates), context.temp_allocator)
	copy(out, containers)
	copy(out[len(containers):], templates)
	return out, ""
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

// pod_logs returns the end of the container's log, whether it runs or not.
pod_logs :: proc(p: ^Provider, node, id: string, kind: Os_Kind) -> (text, err: string) {
	resp: Http_Response
	if resp, err = pod_request(p, "GET", pod_path(id, "/logs?stdout=true&stderr=true&tail=60"), {200}, timeout = 20, body_max = 1 << 20); err != "" {
		return
	}
	return pod_log_text(resp.body), ""
}

// pod_log_text puts the pieces of a container's log together. Each has a header of 8 bytes: the
// stream (0 to 2), three zeros, and how long the piece is.
pod_log_text :: proc(data: []u8) -> string {
	b := strings.builder_make(0, len(data), context.temp_allocator)
	rest := data
	for len(rest) >= 8 && rest[0] <= 2 && rest[1] == 0 && rest[2] == 0 && rest[3] == 0 {
		n := int(rest[4]) << 24 | int(rest[5]) << 16 | int(rest[6]) << 8 | int(rest[7])
		rest = rest[8:]
		n = min(n, len(rest))
		strings.write_bytes(&b, rest[:n])
		rest = rest[n:]
	}
	strings.write_bytes(&b, rest) // without headers, as with a terminal
	return strings.to_string(b)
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

// pod_check_template: an image may be one that OrcJo's tags are not on, so it is not in pod_list.
@(private = "file")
pod_check_template :: proc(p: ^Provider, t: Template, listed: bool, c: ^Checks) -> bool {
	if listed {
		return true
	}
	if _, err := pod_request(p, "GET", fmt.tprintf("images/%s/exists", t.id), {204}); err != "" {
		check_note(c, .Failed, fmt.tprintf("provider %s", p.name), "image %s: %s. Build it, or change the pool's `templates`", t.id, err)
		return false
	}
	return true
}
