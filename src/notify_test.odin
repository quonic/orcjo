package orcjo

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"
import "core:time"

@(private = "file")
titles :: proc(list: []Notify_Message) -> string {
	out := make([]string, len(list), context.temp_allocator)
	for m, i in list {
		out[i] = strings.concatenate({"over: " if m.over else "", m.title}, context.temp_allocator)
	}
	return strings.join(out, "; ", context.temp_allocator)
}

@(private = "file")
at :: proc(seconds: i64) -> time.Time {
	return time.unix(1_000_000 + seconds, 0)
}

@(private = "file")
notifier_free :: proc(n: ^Notifier) {
	for m in n.queue {
		notify_message_free(m)
	}
	for k, s in n.problems {
		delete(k)
		delete(s.over)
	}
	delete(n.problems)
	delete(n.queue)
	free(n)
}

@(test)
test_notify_update :: proc(t: ^testing.T) {
	n := notifier_make({url = "https://x", delay = 120})
	defer notifier_free(n)
	down := []Problem{{key = "provider/pve", title = "pve down", over = "pve back"}}
	unknown := []Problem{{key = "provider/pve", title = "pve down", over = "pve back", unknown = true}}
	step :: proc(t: ^testing.T, n: ^Notifier, wrong: []Problem, seconds: i64, want: string, loc := #caller_location) {
		testing.expect_value(t, titles(notify_update(n, wrong, at(seconds))), want, loc = loc)
	}
	// A blip says nothing, and is forgotten.
	step(t, n, down, 0, "")
	step(t, n, nil, 5, "")
	step(t, n, nil, 130, "")
	testing.expect_value(t, len(n.problems), 0)

	// It lasts: one message. It is over: one more, once that lasts too.
	step(t, n, down, 200, "")
	step(t, n, down, 319, "")
	step(t, n, down, 320, "pve down")
	step(t, n, down, 5000, "")
	step(t, n, nil, 5005, "")
	step(t, n, down, 5010, "") // back again: still the same problem
	step(t, n, nil, 5015, "")
	step(t, n, unknown, 5200, "") // not known: neither there nor over
	out := notify_update(n, nil, at(5201))
	testing.expect_value(t, titles(out), "over: pve back")
	testing.expect_value(t, out[0].text, "It lasted 1 h 20 min.")
	testing.expect_value(t, out[0].key, "provider/pve")
	testing.expect_value(t, len(n.problems), 0)
	step(t, n, unknown, 5300, "") // and not a problem because of that
	testing.expect_value(t, len(n.problems), 0)

	// Two blips are not a problem, also if they are `delay` apart.
	step(t, n, down, 5400, "")
	step(t, n, nil, 5405, "")
	step(t, n, nil, 5515, "")
	step(t, n, down, 5520, "")
	step(t, n, nil, 5525, "")
	step(t, n, nil, 5650, "")
	testing.expect_value(t, len(n.problems), 0)

	// Coming and going all the time is one: half the time there takes twice as long.
	for s := i64(6000); s < 6240; s += 20 {
		step(t, n, down if s % 40 == 0 else nil, s, "")
	}
	step(t, n, down, 6240, "pve down")

	// What does not come and go is told at once.
	failed := []Problem{{key = "provider/pve"}, {key = "build/x", title = "build failed", over = "fine", at_once = true}}
	step(t, n, failed, 6245, "build failed")
}

@(test)
test_notify_request :: proc(t: ^testing.T) {
	m := Notify_Message{key = "provider/pve", title = `Provider "pve" does not answer`, text = "Its pools take no jobs.", at = 7}
	cfg := Notify_Config{url = "https://hook.example.com/s3cret", link = "https://orcjo.example.com"}
	body :: proc(r: Http_Request) -> string {return string(r.body)}
	headers :: proc(r: Http_Request) -> string {return strings.join(r.headers, "\n", context.temp_allocator)}

	r := notify_request(cfg, m)
	Message :: struct {
		event, key, title, text, url: string,
		time:                         i64,
	}
	got: Message
	testing.expect(t, json.unmarshal(r.body, &got, allocator = context.temp_allocator) == nil)
	testing.expect_value(t, got, Message{"problem", m.key, m.title, m.text, cfg.link, 7})
	testing.expect(t, r.method == "POST" && r.url == cfg.url && headers(r) == "Content-Type: application/json", headers(r))

	cfg.format = .Slack
	testing.expect_value(t, body(notify_request(cfg, m)), `{"text":"OrcJo: Provider \"pve\" does not answer\nIts pools take no jobs.\nhttps://orcjo.example.com"}`)
	cfg.format = .Discord
	cfg.link = ""
	testing.expect_value(t, body(notify_request(cfg, m)), `{"content":"OrcJo: Provider \"pve\" does not answer\nIts pools take no jobs."}`)
	cfg.format = .Ntfy
	cfg.token = "tk"
	cfg.link = "https://orcjo.example.com"
	r = notify_request(cfg, m)
	testing.expect_value(t, body(r), m.text)
	testing.expect_value(t, headers(r), "Authorization: Bearer tk\nTitle: OrcJo: Provider \"pve\" does not answer\nTags: warning\nPriority: high\nClick: https://orcjo.example.com")
}

@(test)
test_notify_deliver :: proc(t: ^testing.T) {
	@(static) tries: int
	@(static) answer: int // HTTP status; 0 = no connection
	@(static) late: bool // the last message says that it is
	tries = 0
	n := Notifier{cfg = {url = "https://hook.example.com/s3cret"}}
	n.transport = proc(req: Http_Request) -> (Http_Response, string) {
		tries += 1
		late = strings.contains(string(req.body), "Text. (This was 10 min ago.)")
		if answer == 0 {
			return {}, strings.concatenate({"POST ", req.url, ": Connection refused"}, context.temp_allocator)
		}
		return {status = answer}, ""
	}
	again := []time.Duration{0, 0}
	m := Notify_Message{text = "Text.", at = time.time_to_unix(time.now())}
	err := notify_deliver(&n, m, again)
	testing.expect_value(t, err, "POST the address in [notify]: Connection refused")
	testing.expect_value(t, tries, 3)
	tries, answer = 0, 503
	testing.expect_value(t, notify_deliver(&n, {}, again), "the receiver answered HTTP 503")
	testing.expect_value(t, tries, 3)
	tries, answer = 0, 404 // trying again would not help
	testing.expect_value(t, notify_deliver(&n, {}, again), "the receiver answered HTTP 404")
	testing.expect_value(t, tries, 1)
	tries, answer = 0, 204
	testing.expect_value(t, notify_deliver(&n, m, again), "")
	testing.expect_value(t, tries, 1)
	testing.expect(t, !late)
	m.at -= 600
	testing.expect_value(t, notify_deliver(&n, m, again), "")
	testing.expect(t, late)
}

// When the receiver can't keep up, the oldest messages go.
@(test)
test_notify_queue :: proc(t: ^testing.T) {
	context.logger = log.nil_logger()
	n := notifier_make({url = "https://x"})
	defer notifier_free(n)
	for i in 0 ..< NOTIFY_QUEUE + 2 {
		notify_enqueue(n, {key = "k", title = fmt.tprintf("m%d", i), text = "t"})
	}
	testing.expect_value(t, len(n.queue), NOTIFY_QUEUE)
	testing.expect_value(t, n.queue[0].title, "m2")
	testing.expect_value(t, n.queue[NOTIFY_QUEUE - 1].title, fmt.tprintf("m%d", NOTIFY_QUEUE + 1))
}

@(test)
test_notify_config :: proc(t: ^testing.T) {
	base := "[forgejo]\nurl = https://g/\ntoken_env = T\n[provider.p]\ntype = proxmox\nurl = https://a:8006/\ntoken_id_env = T\ntoken_secret_env = T\n[pool.a]\nlabels = a\ntemplates = n:1\n"
	getenv :: proc(key: string) -> string {
		switch key {
		case "U": return "https://hook.example.com/s3cret"
		case "BAD": return "hook.example.com/s3cret"
		}
		return "x"
	}
	load :: proc(base, extra: string, getenv: proc(key: string) -> string) -> (Config, string) {
		return config_load(strings.concatenate({base, extra}, context.temp_allocator), getenv, context.temp_allocator)
	}
	cfg, err := load(base, "", getenv)
	testing.expect(t, err == "" && cfg.notify.url == "", err)
	cfg, err = load(base, "[notify]\nurl_env = U\n", getenv)
	testing.expect(t, err == "" && cfg.notify.url == "https://hook.example.com/s3cret" && cfg.notify.format == .Json && cfg.notify.delay == 120 && cfg.notify.job_waits == 3600 && cfg.notify.token == "", err)
	cfg, err = load(base, "[notify]\nurl_env = U\nformat = ntfy\ntoken_env = X\ndelay = 0\njob_waits = 0\n", getenv)
	testing.expect(t, err == "" && cfg.notify.format == .Ntfy && cfg.notify.delay == 0 && cfg.notify.job_waits == 0 && cfg.notify.token == "x", err)
	for bad in ([][2]string{{"format = ntfy\n", "url_env or url_file"}, {"url = https://x\n", "url_env or url_file"}, {"url_env = U\nformat = mail\n", "format must be"}, {"url_env = U\ndelay = soon\n", "delay"}, {"url_env = BAD\n", "must start with"}, {"url_env = https://hook.example.com/s3cret\n", "not the secret itself"}, {"url_file = https://hook.example.com/s3cret\n", "cannot read the file"}, {"url_file = /dev/null\n", "is empty"}}) {
		_, err = load(base, strings.concatenate({"[notify]\n", bad[0]}, context.temp_allocator), getenv)
		testing.expectf(t, strings.contains(err, bad[1]) && !strings.contains(err, "s3cret"), "%q: got %q", bad[0], err)
	}
}
