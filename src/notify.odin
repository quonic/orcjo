package orcjo

// Notifications: one message when something starts to need attention, and one when it is over,
// through a webhook ([notify] in the configuration). At the end of each tick the main loop works
// out what is wrong; a thread of its own sends the messages, so that a slow receiver never holds
// up a poll.
//
// The messages go to someone else's server. So they only say what is wrong, in OrcJo's own words
// with names from the configuration: no errors, no names of jobs or repositories. Those may have
// addresses or secrets in them, or text meant for a chat program. The web interface has the rest.

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

NOTIFY_FAILURES :: 3 // launches of a pool that fail in a row before it counts as a problem
NOTIFY_QUEUE :: 50 // messages that wait to be sent, at most; then the oldest go
NOTIFY_TIMEOUT :: 20 // seconds for one request
NOTIFY_LATE :: 5 * time.Minute // a message sent this long after it was made says so

@(rodata)
NOTIFY_RETRIES := []time.Duration{5 * time.Second, 30 * time.Second, 2 * time.Minute} // pauses before the next tries

Notify_Format :: enum {
	Json,
	Ntfy,
	Slack,
	Discord,
}

@(rodata)
notify_format_names := [Notify_Format]string {
	.Json    = "json",
	.Ntfy    = "ntfy",
	.Slack   = "slack",
	.Discord = "discord",
}

// Notify_Config: the [notify] section. Without an address there are no notifications.
Notify_Config :: struct {
	url:       string, // a secret: whoever has it can send messages there
	token:     string, // sent as "Authorization: Bearer", if set
	format:    Notify_Format,
	delay:     int, // seconds a problem must be there, and then be gone, before a message says so
	job_waits: int, // seconds a job may wait before it is a problem; 0 = any time
	link:      string, // the web interface, or ""
}

// Problem: something that needs attention, as one tick sees it. Temp-allocated.
Problem :: struct {
	key:     string, // the same in each tick
	title:   string, // "Provider pve does not answer"
	text:    string, // what that means
	over:    string, // the title when it is over: "Provider pve answers again"
	unknown: bool, // this tick can't tell whether it is there: leave it as it was
	at_once: bool, // it does not come and go: don't wait for `delay`
}

// Problem_State: a problem from the first tick that saw it until it has been gone for a while.
Problem_State :: struct {
	since: time.Time,
	there: time.Duration, // how long it was there in all, as far as the ticks can tell
	gone:  time.Time, // since when it is gone, {} while it is there
	told:  bool, // a message said so
	over:  string, // heap
}

Notify_Message :: struct {
	key, title, text: string,
	over:             bool,
	at:               i64, // unix time
}

Notifier :: struct {
	cfg:       Notify_Config,
	transport: proc(req: Http_Request) -> (Http_Response, string), // http_do; tests replace it
	problems:  map[string]Problem_State, // main thread only; keys heap-owned
	last:      time.Time, // the last notify_update (main thread only)
	mu:        sync.Mutex, // guards queue
	ready:     sync.Cond,
	queue:     [dynamic]Notify_Message, // heap, with its strings
}

notifier_make :: proc(cfg: Notify_Config) -> ^Notifier {
	n := new(Notifier)
	n.cfg = cfg
	n.transport = http_do
	n.problems = make(map[string]Problem_State)
	n.queue = make([dynamic]Notify_Message)
	return n
}

// notify_start starts the thread that sends.
notify_start :: proc(n: ^Notifier) {
	thread.create_and_start_with_poly_data(n, proc(n: ^Notifier) {
		context.logger = g_logger
		for {
			sync.mutex_lock(&n.mu)
			for len(n.queue) == 0 {
				sync.cond_wait(&n.ready, &n.mu)
			}
			m := n.queue[0]
			ordered_remove(&n.queue, 0)
			sync.mutex_unlock(&n.mu)
			if err := notify_deliver(n, m, NOTIFY_RETRIES); err != "" {
				log.errorf("notification %q not sent: %s", m.title, err)
			}
			notify_message_free(m)
			free_all(context.temp_allocator)
		}
	}, self_cleanup = true)
}

notify_message_free :: proc(m: Notify_Message) {
	delete(m.key)
	delete(m.title)
	delete(m.text)
}

// notify_tick takes note of what this tick saw, and queues the messages that follow from it.
notify_tick :: proc(d: ^Daemon, v: ^Tick_View) {
	n := d.notifier
	if n == nil {
		return
	}
	for m in notify_update(n, problems_now(d, v), time.now()) {
		log.infof("notification: %s", m.title)
		notify_enqueue(n, m)
	}
}

// notify_enqueue leaves a message for the thread that sends. If it can't keep up, the oldest
// messages go.
notify_enqueue :: proc(n: ^Notifier, m: Notify_Message) {
	sync.guard(&n.mu)
	if len(n.queue) >= NOTIFY_QUEUE {
		log.warnf("notification %q not sent: too many wait", n.queue[0].title)
		notify_message_free(n.queue[0])
		ordered_remove(&n.queue, 0)
	}
	append(&n.queue, Notify_Message{key = strings.clone(m.key), title = strings.clone(m.title), text = strings.clone(m.text), over = m.over, at = m.at})
	sync.cond_signal(&n.ready)
}

// problems_now lists what needs attention, as far as this tick can tell.
problems_now :: proc(d: ^Daemon, v: ^Tick_View) -> []Problem {
	out := make([dynamic]Problem, 0, 8, context.temp_allocator)

	forgejo := Problem {
		key   = "forgejo",
		title = "Forgejo does not answer",
		text  = "OrcJo cannot read the waiting jobs, so it starts no new ones.",
		over  = "Forgejo answers again",
	}
	if !v.checked {
		forgejo.unknown = true // OrcJo does not ask while no provider answers
		append(&out, forgejo)
	} else if !v.jobs_known {
		append(&out, forgejo)
	}

	for pr, i in d.cfg.providers {
		if i < len(v.providers) && v.providers[i].ok {
			continue
		}
		pools := make([dynamic]string, 0, 4, context.temp_allocator)
		for p in d.cfg.pools {
			if p.provider == i {
				append(&pools, p.name)
			}
		}
		append(&out, Problem {
			key   = fmt.tprintf("provider/%s", pr.name),
			title = fmt.tprintf("Provider %s does not answer", pr.name),
			text  = fmt.tprintf("Its pools take no jobs until it does: %s.", strings.join(pools[:], ", ", context.temp_allocator)) if len(pools) > 0 else "No pool uses it.",
			over  = fmt.tprintf("Provider %s answers again", pr.name),
		})
	}

	for p, i in d.cfg.pools {
		none := Problem {
			key   = fmt.tprintf("template/%s", p.name),
			title = fmt.tprintf("Pool %s has no template", p.name),
			text  = "There is nothing to make its machines from. Its jobs wait, or go to another pool.",
			over  = fmt.tprintf("Pool %s has a template again", p.name),
		}
		if p.provider >= len(v.providers) || !v.providers[p.provider].ok || i >= len(v.templates) {
			none.unknown = true
			append(&out, none)
		} else if len(v.templates[i]) == 0 {
			append(&out, none)
		}
	}

	sync.mutex_lock(&d.mu)
	for p in d.cfg.pools {
		pool := p.name
		if max(d.pool_failures[pool], d.trouble[pool].failures) >= NOTIFY_FAILURES {
			append(&out, Problem {
				key     = fmt.tprintf("launch/%s", pool),
				title   = fmt.tprintf("Launches in pool %s keep failing", pool),
				text    = fmt.tprintf("The last %d or more failed. The Statistics page and the log say why.", NOTIFY_FAILURES),
				over    = fmt.tprintf("Launches in pool %s work again", pool),
				unknown = v.paused[pool], // nothing tries while it is paused
			})
		}
	}
	for target, f in d.build_failed {
		if !f.failing { // someone stopped it
			continue
		}
		parts := strings.split(target, "/", context.temp_allocator) // target_key
		place := parts[1] if len(parts) < 3 || parts[2] == "" else fmt.tprintf("%s, %s", parts[1], parts[2])
		append(&out, Problem {
			key     = fmt.tprintf("build/%s", target),
			title   = fmt.tprintf("The build of template %s failed (%s)", parts[0], place),
			text    = "Pools that use it go on with the template they have, if there is one.",
			over    = fmt.tprintf("The build of template %s no longer fails (%s)", parts[0], place),
			at_once = true,
		})
	}
	launching := make(map[string]bool, len(d.launching), context.temp_allocator)
	for h in d.launching { // a launch frees its key when it ends
		launching[strings.clone(h, context.temp_allocator)] = true
	}
	sync.mutex_unlock(&d.mu)

	if d.notifier.cfg.job_waits > 0 {
		limit := time.Duration(d.notifier.cfg.job_waits) * time.Second
		late, unserved := 0, 0
		now := time.now()
		for j in v.jobs {
			since, seen := d.first_seen[j.key]
			if !seen || time.diff(since, now) < limit || launching[j.key] || has_machine(d, v, j.key) {
				continue
			}
			if len(find_pools(d.cfg.pools, j.scopes[:], j.runs_on, nil)) == 0 {
				unserved += 1
			} else {
				late += 1
			}
		}
		after := short_duration(i64(d.notifier.cfg.job_waits))
		waits := Problem {
			key     = "waiting",
			title   = fmt.tprintf("Jobs wait for more than %s", after),
			text    = fmt.tprintf("%d so far. The Overview page says why each one waits.", late),
			over    = fmt.tprintf("No job waits for more than %s any more", after),
			unknown = !v.jobs_known,
		}
		if late > 0 || waits.unknown {
			append(&out, waits)
		}
		no_pool := Problem {
			key     = "unserved",
			title   = fmt.tprintf("Jobs that no pool can run wait for more than %s", after),
			text    = fmt.tprintf("%d so far. Perhaps a label in a workflow is wrong, or another runner is down.", unserved),
			over    = fmt.tprintf("No job without a pool waits for more than %s any more", after),
			unknown = !v.jobs_known,
		}
		if unserved > 0 || no_pool.unknown {
			append(&out, no_pool)
		}
	}
	return out[:]
}

// notify_update compares what is wrong now with what was, and returns the messages to send, temp-
// allocated. A problem that comes and goes stays one problem: people are told once it has been there
// for `delay` in all, and it is over once it has been gone for `delay` at a stretch. One that went
// before anyone was told ends without a message.
notify_update :: proc(n: ^Notifier, now_wrong: []Problem, now: time.Time) -> []Notify_Message {
	out := make([dynamic]Notify_Message, 0, 4, context.temp_allocator)
	delay := time.Duration(n.cfg.delay) * time.Second
	step := time.diff(n.last, now) // only for problems that an earlier update saw
	n.last = now
	seen := make(map[string]bool, len(now_wrong), context.temp_allocator)
	for p in now_wrong {
		seen[p.key] = true
		if p.key not_in n.problems {
			if p.unknown {
				continue
			}
			key_put(&n.problems, p.key, Problem_State{since = now, there = -step, over = strings.clone(p.over)})
		}
		s := &n.problems[p.key]
		if p.unknown {
			continue
		}
		s.gone = {}
		s.there += step
		if !s.told && (p.at_once || s.there >= delay) {
			s.told = true
			append(&out, Notify_Message{key = p.key, title = p.title, text = p.text, at = time.time_to_unix(now)})
		}
	}
	over := make([dynamic]string, 0, 4, context.temp_allocator)
	for key, &s in n.problems {
		if seen[key] {
			continue
		}
		if s.gone == {} {
			s.gone = now
		}
		if time.diff(s.gone, now) >= delay {
			append(&over, key)
		}
	}
	slice.sort(over[:])
	for key in over {
		s := n.problems[key]
		if s.told {
			append(&out, Notify_Message{key = strings.clone(key, context.temp_allocator), title = strings.clone(s.over, context.temp_allocator), text = fmt.tprintf("It lasted %s.", short_duration(i64(time.duration_seconds(time.diff(s.since, s.gone))))), over = true, at = time.time_to_unix(now)})
		}
		delete(s.over)
		key_drop(&n.problems, key)
	}
	return out[:]
}

// notify_request makes the request for one message.
notify_request :: proc(cfg: Notify_Config, m: Notify_Message) -> Http_Request {
	headers := make([dynamic]string, 0, 6, context.temp_allocator)
	if cfg.token != "" {
		append(&headers, fmt.tprintf("Authorization: Bearer %s", cfg.token))
	}
	body: string
	line := fmt.tprintf("OrcJo: %s\n%s", m.title, m.text) // for chat programs
	if cfg.link != "" {
		line = fmt.tprintf("%s\n%s", line, cfg.link)
	}
	switch cfg.format {
	case .Ntfy:
		append(&headers, fmt.tprintf("Title: OrcJo: %s", m.title), "Tags: white_check_mark" if m.over else "Tags: warning", "Priority: default" if m.over else "Priority: high")
		if cfg.link != "" {
			append(&headers, fmt.tprintf("Click: %s", cfg.link))
		}
		body = m.text
	case .Slack:
		Slack :: struct {
			text: string,
		}
		body = to_json(Slack{line})
	case .Discord:
		Discord :: struct {
			content: string,
		}
		body = to_json(Discord{line})
	case .Json:
		Message :: struct {
			event:  string, // "problem" or "over"
			key:    string, // the same for a problem and its end
			title:  string,
			text:   string,
			url:    string,
			time:   i64,
		}
		body = to_json(Message{event = "over" if m.over else "problem", key = m.key, title = m.title, text = m.text, url = cfg.link, time = m.at})
	}
	if cfg.format != .Ntfy {
		append(&headers, "Content-Type: application/json")
	}
	return Http_Request{method = "POST", url = cfg.url, headers = headers[:], body = transmute([]u8)body, timeout = NOTIFY_TIMEOUT}
}

@(private = "file")
to_json :: proc(v: any) -> string {
	data, _ := json.marshal(v, allocator = context.temp_allocator)
	return string(data)
}

// notify_deliver sends one message, and tries again if the receiver may only be busy or away. The
// error never has the address in it.
notify_deliver :: proc(n: ^Notifier, message: Notify_Message, retries: []time.Duration) -> (err: string) {
	for try := 0;; try += 1 {
		m := message
		if late := time.since(time.unix(m.at, 0)); late > NOTIFY_LATE {
			m.text = fmt.tprintf("%s (This was %s ago.)", m.text, short_duration(i64(time.duration_seconds(late))))
		}
		resp, herr := n.transport(notify_request(n.cfg, m))
		switch {
		case herr != "":
			err, _ = strings.replace_all(herr, n.cfg.url, "the address in [notify]", context.temp_allocator)
		case resp.status >= 200 && resp.status <= 299:
			return ""
		case:
			err = fmt.tprintf("the receiver answered HTTP %d", resp.status)
			if resp.status < 500 && resp.status != 429 && resp.status != 408 {
				return
			}
		}
		if try >= len(retries) {
			return
		}
		time.sleep(retries[try])
	}
}

// notify_test sends a message to see whether [notify] works (orcjo --test-notify).
notify_test :: proc(cfg: Notify_Config) -> (err: string) {
	n := Notifier{cfg = cfg, transport = http_do}
	return notify_deliver(&n, {key = "test", title = "Test message", text = "If you can read this, notifications work.", at = time.time_to_unix(time.now())}, nil)
}
