package orcjo

import "core:strings"
import "core:testing"

@(test)
test_machine_log_clean :: proc(t: ^testing.T) {
	key := "0123456789abcdef0123456789ABCDEF01234567"
	for c in ([][2]string {
		{"", ""},
		{"  a\tb\r\n\n", "a\tb"},
		{"\x1b[1;31mred\x1b[0m \x1b", "red"},
		{"\x1b[31", ""},
		{"a\x00b\x07c\x7f", "abc"},
		{"caf\u00e9 \u2713", "caf\u00e9 \u2713"},
		{"a\u202eb\u200bc\ufeffd\u0085e\u2066\u061c\U000e0041f", "abcdef"},
		{"a\xffb\xc3", "ab"},
		{"deadbeef 1234", "deadbeef 1234"},
		{"token 0123456789abcdef0123456789abcdef.", "token \u2026."},
		{"0123456789abcdef0123456789abcde", "0123456789abcdef0123456789abcde"}, // one digit short
	}) {
		testing.expect_value(t, machine_log_clean(c[0]), c[1])
	}
	testing.expect_value(t, machine_log_clean(strings.concatenate({"x=", key, "&"}, context.temp_allocator)), "x=\u2026&")
	// A terminal's colours in a key don't save it from being found.
	testing.expect(t, !strings.contains(machine_log_clean("0123456789abcdef\x1b[0m0123456789abcdef"), "0123456789abcdef"))
	testing.expect_value(t, machine_log_clean("my secret-word here", "secret-word"), "my \u2026 here")

	// The end of a long one, from the start of a line.
	long := strings.concatenate({"first\n", strings.repeat("line\n", MACHINE_LOG_MAX / 5, context.temp_allocator), "last"}, context.temp_allocator)
	out := machine_log_clean(long)
	testing.expect(t, len(out) <= MACHINE_LOG_MAX && strings.has_prefix(out, "line\n") && strings.has_suffix(out, "\nlast"))
	out = machine_log_clean(strings.repeat("\u2713", MACHINE_LOG_MAX, context.temp_allocator)) // one line, cut inside a letter
	testing.expect(t, len(out) <= MACHINE_LOG_MAX && len(out) > MACHINE_LOG_MAX - 4 && strings.has_prefix(out, "\u2713"))
}

@(test)
test_machine_log_wanted :: proc(t: ^testing.T) {
	for kind in End_Kind {
		testing.expect_value(t, machine_log_wanted(kind, false), kind == .Not_Taken || kind == .Runner_Gone || kind == .Offline)
	}
	testing.expect(t, machine_log_wanted(.Finished, true) && !machine_log_wanted(.Removed, true))
}

@(private = "file", thread_local)
pve_log_bodies: [dynamic]int

// A machine's agent may be a job's own by now: OrcJo reads no more of its answer than it needs.
@(test)
test_pve_logs_limit :: proc(t: ^testing.T) {
	pp := new(Pve_Provider, context.temp_allocator)
	pp.api = pve_make({"https://pve3:8006"}, "id", "s", nil, context.temp_allocator)
	pve_log_bodies = make([dynamic]int, context.temp_allocator)
	pp.api.transport = proc(req: Http_Request) -> (Http_Response, string) {
		append(&pve_log_bodies, req.body_max)
		body := `{"data":{"pid":4}}` if req.method == "POST" else `{"data":{"exited":1,"exitcode":0,"out-data":"waiting for a job\n"}}`
		return {status = 200, sent = true, body = transmute([]u8)body}, ""
	}
	p := Provider{name = "pve", type = &proxmox_provider, data = pp}
	text, err := pve_logs(&p, "pve3", "101", .Linux)
	testing.expect(t, err == "" && text == "waiting for a job\n", err)
	testing.expect_value(t, len(pve_log_bodies), 2)
	for n in pve_log_bodies {
		testing.expect_value(t, n, 1 << 20)
	}
}
