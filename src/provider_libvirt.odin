package orcjo

// The libvirt provider: one QEMU/KVM virtual machine per job, through virsh.
//
// [provider.NAME]
// type = libvirt
// url = ssh://HOST/run/user/1001/libvirt/libvirt-sock   a socket on another host, through ssh, or
//       unix:///run/user/1001/libvirt/libvirt-sock      a local one
// ssh_config = /etc/orcjo/ssh_config                    optional ssh_config file (ssh -F)
// mode = session                                        session (a user's libvirt) or system
// storage_pool = orcjo                                  where the job VMs' disks go
//
// Templates are names of shut-off domains (VMs) with one disk (templates/linux, templates/windows;
// OrcJo builds Linux ones itself: provider_libvirt_build.odin).
// One that carries template tags in its metadata is listed as a template, and a pool can name its
// definition (`templates = @name`).
// A job VM is a copy of the template's definition whose disk is a qcow2 overlay on the template's,
// so it is made in well under a second. ORCJO_ID anywhere in the definition becomes the VM's name.
// A UEFI VM gets a fresh copy of the firmware's variable store, not the template's.
// OrcJo's tag string and the VM's start time are elements of the domain's metadata.

import "core:encoding/base64"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:strconv"
import "core:strings"
import "core:time"
import "core:unicode/utf8"

libvirt_provider := Provider_Type {
	name            = "libvirt",
	template_syntax = "a domain name",
	fields          = {
		{key = "url", title = "Address", required = true, help = "Such as ssh://host/run/user/1001/libvirt/libvirt-sock or unix:///path/to/libvirt-sock"},
		SSH_CONFIG_FIELD,
		{key = "mode", title = "Mode", default = "session", options = {"session", "system"}, help = "A user's own libvirt, or the whole host's."},
		{key = "storage_pool", title = "Storage pool", default = "orcjo", help = "Where the job machines' disks go."},
		MAX_MEMORY_FIELD,
	},
	open            = lv_open,
	parse_template  = lv_parse_template,
	list            = lv_list,
	new_id          = random_machine_id,
	create          = lv_create,
	start           = lv_start,
	stop            = lv_stop,
	destroy         = lv_destroy,
	status          = lv_status,
	set_tags        = lv_set_tags,
	agent_ping      = lv_ping,
	write_file      = lv_write_file,
	has_address     = lv_has_address,
	logs            = lv_logs,
	build           = lv_build,
	mark_template   = proc(p: ^Provider, node, id, tags: string, rejected: bool) -> string {return lv_set_tags(p, node, id, tags, "")},
	remove_template = lv_remove_template,
	forget          = proc(p: ^Provider) {host_socket_forget(&lv_of(p).socket)},
}

LV_TAGS :: "urn:orcjo:tags" // metadata namespaces
LV_STARTED :: "urn:orcjo:started"
LV_PLACEHOLDER :: "ORCJO_ID"

Libvirt :: struct {
	socket:       Host_Socket,
	mode:         string, // session | system
	storage_pool: string,
	run:          proc(command: []string, stdin: string, timeout: int) -> (stdout, stderr: string, code: int, err: string), // run_command; tests replace it
	transport:    proc(req: Http_Request) -> (Http_Response, string), // http_do, for a build's download; tests replace it
	scratch:      string, // where a build keeps the cloud image until it is on the host; "" = TMPDIR, or /var/tmp
}

lv_of :: proc(p: ^Provider) -> ^Libvirt {
	return (^Libvirt)(p.data)
}

lv_open :: proc(s: Provider_Section) -> (data: rawptr, err: string) {
	lv := new(Libvirt)
	lv.run = run_command
	lv.transport = http_do
	if err = host_socket_open(&lv.socket, s, "libvirt-sock"); err != "" {return nil, err}
	lv.mode = strings.clone(section_get(s, "mode", "session"))
	if lv.mode != "session" && lv.mode != "system" {
		return nil, fmt.tprintf("config: [%s] mode must be session or system", s.section)
	}
	lv.storage_pool = strings.clone(section_get(s, "storage_pool", "orcjo"))
	if !lv_valid_name(lv.storage_pool) {
		return nil, fmt.tprintf("config: [%s] storage_pool: may only use letters, digits, '.', '_' and '-'", s.section)
	}
	return lv, ""
}

// lv_valid_name: names that need no quoting anywhere and can't be taken for an option.
lv_valid_name :: proc(s: string) -> bool {
	for ch in s {
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', '_', '-':
		case:
			return false
		}
	}
	return s != "" && s[0] != '-' && s[0] != '.'
}

lv_parse_template :: proc(s: string) -> (t: Template, ok: bool) {
	return Template{id = s}, lv_valid_name(s)
}

// virsh_run runs virsh. errors holds its messages on one line; err is set if it could not be run.
virsh_run :: proc(p: ^Provider, args: []string, stdin := "", timeout := 30) -> (out, errors: string, code: int, err: string) {
	lv := lv_of(p)
	socket: string
	if socket, err = host_socket_path(&lv.socket); err != "" {
		return
	}
	cmd := make([dynamic]string, 0, len(args) + 6, context.temp_allocator)
	uri := fmt.tprintf("qemu+unix:///%s?socket=%s", lv.mode, url_escape_string(socket))
	append(&cmd, "env", "LC_ALL=C", "virsh", "-q", "-c", uri) // LC_ALL: its messages are matched below
	append(&cmd, ..args)
	if out, errors, code, err = lv.run(cmd[:], stdin, timeout); err != "" {
		return out, errors, code, fmt.tprintf("libvirt: virsh: %s", err)
	}
	b := strings.builder_make(context.temp_allocator)
	it := errors
	for line in strings.split_lines_iterator(&it) {
		msg := strings.trim_space(strings.trim_prefix(line, "error: "))
		if msg == "" {
			continue
		}
		if strings.builder_len(b) > 0 {
			strings.write_string(&b, "; ")
		}
		strings.write_string(&b, msg)
	}
	return out, strings.to_string(b), code, ""
}

// virsh runs one virsh command. A failure whose message contains `unless` counts as success.
virsh :: proc(p: ^Provider, args: ..string, stdin := "", timeout := 30, unless := "") -> (out: string, err: string) {
	errors: string
	code: int
	if out, errors, code, err = virsh_run(p, args, stdin, timeout); err != "" {
		return
	}
	if code != 0 && (unless == "" || !strings.contains(errors, unless)) {
		return "", fmt.tprintf("libvirt: virsh %s: %s", args[0], truncate(errors != "" ? errors : fmt.tprintf("exit status %d", code), 300))
	}
	return
}

// lv_machine reads a Machine from `virsh dumpxml`. Only a running domain has an id attribute.
lv_machine :: proc(xml: string, now_unix: i64) -> Machine {
	m := Machine{id = xml_unescape(between(xml, "<name>", "</name>")), status = "stopped"}
	if strings.contains(between(xml, "<domain ", ">"), " id='") {
		m.status = "running"
	}
	// Other elements hold text from people; in it "<" is always escaped.
	meta := between(xml, "\n  <metadata>", "\n  </metadata>")
	m.tags = xml_unescape(lv_metadata(meta, LV_TAGS))
	m.template = has_template_tag(m.tags)
	if kib, ok := strconv.parse_i64_of_base(between(xml, "\n  <memory unit='KiB'>", "</memory>"), 10); ok { // dumpxml always writes KiB
		m.mem = kib << 10
	}
	if started, ok := strconv.parse_i64_of_base(lv_metadata(meta, LV_STARTED), 10); ok && m.status == "running" {
		m.uptime = max(0, now_unix - started)
	}
	return m
}

@(private = "file")
lv_metadata :: proc(meta, uri: string) -> string {
	i := strings.index(meta, uri)
	return i < 0 ? "" : between(meta[i:], ">", "<")
}

lv_list :: proc(p: ^Provider) -> (machines: []Machine, err: string) {
	// The main loop waits for this: give up early on a host that does not answer.
	uuids: string
	if uuids, err = virsh(p, "list", "--all", "--uuid", timeout = 15); err != "" {
		return
	}
	script := strings.builder_make(context.temp_allocator)
	for uuid in strings.fields(uuids, context.temp_allocator) {
		fmt.sbprintf(&script, "dumpxml %s; ", uuid)
	}
	if strings.builder_len(script) == 0 {
		return
	}
	dumps, errors: string
	if dumps, errors, _, err = virsh_run(p, {strings.to_string(script)}, timeout = 15); err != "" {
		return
	}
	now := time.time_to_unix(time.now())
	out := make([dynamic]Machine, 0, 16, context.temp_allocator)
	for uuid in strings.fields(uuids, context.temp_allocator) {
		at := strings.index(dumps, fmt.tprintf("\n  <uuid>%s</uuid>", uuid))
		if at < 0 {
			// A domain that was removed since is fine. One that can't be read is not: without its
			// tags OrcJo would take a job as not started and a runner as abandoned.
			if strings.contains(errors, fmt.tprintf("failed to get domain '%s'", uuid)) {
				continue
			}
			return nil, fmt.tprintf("libvirt: reading domain %s: %s", uuid, truncate(errors, 300))
		}
		start := strings.last_index(dumps[:at], "<domain ")
		end := strings.index(dumps[at:], "\n</domain>")
		if start < 0 || end < 0 {
			return nil, fmt.tprintf("libvirt: reading domain %s: unexpected output", uuid)
		}
		// Others' domains too: a pool may name a template that has no tags.
		append(&out, lv_machine(dumps[start:at + end], now))
	}
	return out[:], ""
}

lv_status :: proc(p: ^Provider, node, id: string) -> (st: Machine_Status, err: string) {
	xml: string
	if xml, err = virsh(p, "dumpxml", id); err != "" {
		return
	}
	m := lv_machine(xml, time.time_to_unix(time.now()))
	return Machine_Status{status = m.status, uptime = m.uptime}, ""
}

// lv_clone turns a template's definition (virsh dumpxml --inactive) into a job VM's, and makes
// the definition of its disk. It works on lines: libvirt prints one element per line, indented by
// two spaces a level, with attributes in single quotes and "<" in text escaped.
lv_clone :: proc(template, storage_pool: string, req: Create_Request) -> (domain, volume: string, err: string) {
	if strings.contains(template, "<tpm ") {
		return "", "", "templates with a TPM are not supported"
	}
	b := strings.builder_make(context.temp_allocator)
	backing, format: string
	disks := 0
	in_disk := false
	skip_to := "" // dropping an element, up to the line that ends with this
	text := template
	for line in strings.split_lines_iterator(&text) {
		if skip_to != "" {
			if strings.has_suffix(line, skip_to) {skip_to = ""}
			continue
		}
		l := strings.trim_space(line)
		switch {
		case strings.has_prefix(line, "  <name>"):
			fmt.sbprintf(&b, "  <name>%s</name>\n", req.id)
			fmt.sbprintf(&b, "  <description>%s</description>\n", xml_escape(req.description))
			fmt.sbprintf(&b, "  <metadata>\n    <orcjo:tags xmlns:orcjo=\"%s\">%s</orcjo:tags>\n  </metadata>\n", LV_TAGS, xml_escape(req.tags))
			continue
		case strings.has_prefix(line, "  <metadata>"):
			if !strings.has_suffix(line, "</metadata>") {skip_to = "  </metadata>"}
			continue
		case strings.has_prefix(line, "  <title>"):
			if !strings.has_suffix(line, "</title>") {skip_to = "</title>"}
			continue
		case strings.has_prefix(line, "  <description>"):
			if !strings.has_suffix(line, "</description>") {skip_to = "</description>"}
			continue
		case strings.has_prefix(line, "  <uuid>"), strings.has_prefix(l, "<mac address="):
			continue // libvirt makes new ones
		case strings.has_prefix(l, "<nvram"):
			// The template's own variable store, by its path. Without one, libvirt makes the VM its
			// own from the template attribute (or the firmware's), named after the VM.
			attrs, _, rest := strings.partition(l[len("<nvram"):], ">")
			if strings.has_suffix(attrs, "/") {
				fmt.sbprintln(&b, line)
			} else if strings.has_suffix(rest, "</nvram>") && strings.count(rest, "<") == 1 {
				indent := line[:strings.index(line, "<")]
				fmt.sbprintf(&b, "%s<nvram%s/>\n", indent, attrs)
			} else {
				return "", "", "the template's <nvram> must be a path"
			}
			continue
		case strings.has_prefix(l, "<disk "):
			if in_disk = strings.contains(l, " device='disk'"); in_disk {
				disks += 1
				if !strings.contains(l, "type='file'") {
					return "", "", "the template's disk must be a file"
				}
				changed, _ := strings.replace(line, "type='file'", "type='volume'", 1, context.temp_allocator)
				fmt.sbprintln(&b, changed)
				continue
			}
		case l == "</disk>":
			in_disk = false
		case in_disk && strings.has_prefix(l, "<driver "):
			format = between(l, " type='", "'")
			changed, _ := strings.replace(line, fmt.tprintf(" type='%s'", format), " type='qcow2'", 1, context.temp_allocator)
			fmt.sbprintln(&b, changed)
			continue
		case in_disk && strings.has_prefix(l, "<source "):
			backing = between(l, " file='", "'")
			fmt.sbprintf(&b, "      <source pool='%s' volume='%s'/>\n", storage_pool, lv_volume(req.id))
			continue
		case in_disk && strings.has_prefix(l, "<backingStore"):
			return "", "", "the template's disk may not have a <backingStore>"
		}
		fmt.sbprintln(&b, line)
	}
	if disks != 1 || backing == "" || format == "" {
		return "", "", fmt.tprintf("the template must have one disk with a <driver type> and a <source file> (it has %d)", disks)
	}
	domain, _ = strings.replace_all(strings.to_string(b), LV_PLACEHOLDER, req.id, context.temp_allocator)
	// backing is still escaped, as it has to be here. The size is the backing file's.
	volume = fmt.tprintf(
		"<volume>\n  <name>%s</name>\n  <target><format type='qcow2'/></target>\n  <backingStore><path>%s</path><format type='%s'/></backingStore>\n</volume>\n",
		lv_volume(req.id), backing, format)
	return
}

lv_volume :: proc(id: string) -> string {
	return fmt.tprintf("%s.qcow2", id)
}

lv_create :: proc(p: ^Provider, req: Create_Request) -> (err: string) {
	template, domain, volume: string
	if template, err = virsh(p, "dumpxml", req.template.id, "--inactive"); err != "" {
		return
	}
	if domain, volume, err = lv_clone(template, lv_of(p).storage_pool, req); err != "" {
		return fmt.tprintf("libvirt: template %s: %s", req.template.id, err)
	}
	// The domain first: it has the tags, so whatever happens next, the reaper removes both.
	if _, err = virsh(p, "define", "/dev/stdin", stdin = domain); err != "" {
		return
	}
	if _, err = virsh(p, "vol-create", lv_of(p).storage_pool, "/dev/stdin", stdin = volume); err != "" {
		if derr := lv_destroy(p, "", req.id); derr != "" {
			log.warnf("%s: cleaning up %s: %s", p.name, req.id, derr)
		}
	}
	return
}

lv_start :: proc(p: ^Provider, node, id: string) -> (err: string) {
	// libvirt doesn't tell when a domain was started, so keep it with the domain.
	started := fmt.tprintf("<started>%d</started>", time.time_to_unix(time.now()))
	if _, err = virsh(p, "metadata", id, LV_STARTED, "--config", "--key", "orcjo-started", "--set", started); err != "" {
		return
	}
	_, err = virsh(p, "start", id, timeout = 60)
	return
}

lv_stop :: proc(p: ^Provider, node, id: string) -> (err: string) {
	_, err = virsh(p, "destroy", id, unless = "domain is not running", timeout = 60)
	return
}

// lv_destroy removes the disk first: if that fails, the domain is still there to try again.
lv_destroy :: proc(p: ^Provider, node, id: string) -> (err: string) {
	if _, err = virsh(p, "vol-delete", lv_volume(id), "--pool", lv_of(p).storage_pool, unless = "Storage volume not found"); err != "" {
		return
	}
	_, err = virsh(p, "undefine", id, "--nvram", unless = "failed to get domain")
	return
}

lv_set_tags :: proc(p: ^Provider, node, id, tags, description: string) -> (err: string) {
	element := fmt.tprintf("<tags>%s</tags>", xml_escape(tags))
	running := true
	if _, err = virsh(p, "metadata", id, LV_TAGS, "--live", "--config", "--key", "orcjo", "--set", element); strings.contains(err, "not running") {
		running = false
		_, err = virsh(p, "metadata", id, LV_TAGS, "--config", "--key", "orcjo", "--set", element)
	}
	if err != "" {
		return
	}
	if description != "" {
		// Only for people to read: not worth failing a job for.
		args := []string{"desc", id, "--live", "--config", "--new-desc", printable(description)} if running else []string{"desc", id, "--config", "--new-desc", printable(description)}
		if _, derr := virsh(p, ..args); derr != "" {
			log.warnf("%s: %s", p.name, derr)
		}
	}
	return
}

lv_ping :: proc(p: ^Provider, node, id: string) -> bool {
	_, err := virsh(p, "qemu-agent-command", id, `{"execute":"guest-ping"}`, "--timeout", "5", timeout = 10)
	return err == ""
}

lv_has_address :: proc(p: ^Provider, node, id: string) -> (has: bool, err: string) {
	reply: string
	if reply, err = virsh(p, "qemu-agent-command", id, `{"execute":"guest-network-get-interfaces"}`, "--timeout", "5", timeout = 10); err != "" {
		return
	}
	Interfaces :: struct {
		list: []Agent_Interface `json:"return"`,
	}
	got: Interfaces
	if json.unmarshal(transmute([]u8)reply, &got, allocator = context.temp_allocator) != nil || len(got.list) == 0 {
		return false, fmt.tprintf("libvirt: guest-network-get-interfaces: unexpected answer %q", truncate(reply, 200))
	}
	return agent_has_address(got.list), ""
}

// lv_write_file writes through the guest agent: open, write, close.
lv_write_file :: proc(p: ^Provider, node, id, path, content: string) -> (err: string) {
	Open :: struct {
		execute:   string,
		arguments: struct {
			path, mode: string,
		},
	}
	open, merr := json.marshal(Open{"guest-file-open", {path, "w"}}, allocator = context.temp_allocator)
	if merr != nil {
		return "libvirt: marshal guest-file-open"
	}
	reply: string
	if reply, err = virsh(p, "qemu-agent-command", id, string(open), "--timeout", "10"); err != "" {
		return
	}
	Opened :: struct {
		handle: i64 `json:"return"`,
	}
	o: Opened
	if json.unmarshal(transmute([]u8)reply, &o, allocator = context.temp_allocator) != nil || o.handle == 0 {
		return fmt.tprintf("libvirt: guest-file-open %s: unexpected answer %q", path, truncate(reply, 200))
	}
	// The content may be a secret, so it goes to virsh's stdin and not into its arguments, which
	// other users could read. virsh then also prints the commands: never log its output.
	data := base64.encode(transmute([]u8)content, allocator = context.temp_allocator)
	script := fmt.tprintf(
		"qemu-agent-command %s --timeout 10 '{{\"execute\":\"guest-file-write\",\"arguments\":{{\"handle\":%d,\"buf-b64\":\"%s\"}}}}'\nqemu-agent-command %s --timeout 10 '{{\"execute\":\"guest-file-close\",\"arguments\":{{\"handle\":%d}}}}'\n",
		id, o.handle, data, id, o.handle)
	errors: string
	if reply, errors, _, err = virsh_run(p, {}, stdin = script); err != "" {
		return
	}
	if !strings.contains(reply, fmt.tprintf("\"count\":%d,", len(content))) || !strings.contains(reply, `{"return":{}}`) {
		return fmt.tprintf("libvirt: writing %s in %s: %s", path, id, truncate(errors != "" ? errors : "no confirmation from the guest agent", 300))
	}
	return
}

lv_logs :: proc(p: ^Provider, node, id: string, kind: Os_Kind) -> (text, err: string) {
	b: Build // nothing stops it but the time
	out, _, ran, eerr := lv_guest_exec(p, &b, id, machine_log_command(kind), MACHINE_LOG_TIMEOUT)
	return machine_log_result(p, node, id, out, ran, eerr)
}

// between returns what is after the first `open` and before the next `close`, or "".
between :: proc(s, open, close: string) -> string {
	i := strings.index(s, open)
	if i < 0 {
		return ""
	}
	rest := s[i + len(open):]
	j := strings.index(rest, close)
	return j < 0 ? "" : rest[:j]
}

// printable drops what XML can't hold: control characters and invalid UTF-8.
printable :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for ch in s {
		if ch == '\n' || ch == '\t' || (ch >= ' ' && ch != utf8.RUNE_ERROR && ch != 0xFFFE && ch != 0xFFFF) {
			strings.write_rune(&b, ch)
		}
	}
	return strings.to_string(b)
}

xml_escape :: proc(s: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for ch in printable(s) {
		switch ch {
		case '&': strings.write_string(&b, "&amp;")
		case '<': strings.write_string(&b, "&lt;")
		case '>': strings.write_string(&b, "&gt;")
		case '\'': strings.write_string(&b, "&apos;")
		case '"': strings.write_string(&b, "&quot;")
		case: strings.write_rune(&b, ch)
		}
	}
	return strings.to_string(b)
}

xml_unescape :: proc(s: string) -> string {
	out := s
	for pair in ([][2]string{{"&lt;", "<"}, {"&gt;", ">"}, {"&apos;", "'"}, {"&quot;", "\""}, {"&amp;", "&"}}) {
		out, _ = strings.replace_all(out, pair[0], pair[1], context.temp_allocator)
	}
	return out
}
