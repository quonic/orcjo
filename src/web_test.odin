package orcjo

import "base:runtime"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import http "core:http/server"

@(test)
test_html_escapes_arguments :: proc(t: ^testing.T) {
	b := strings.builder_make(context.temp_allocator)
	html(&b, `<a href="{}">{}</a>{}{}`, `"><script>`, `<b>&'{}`, 7, Raw("<br>"))
	testing.expect_value(t, strings.to_string(b), `<a href="&#34;&gt;&lt;script&gt;">&lt;b&gt;&amp;&#39;{}</a>7<br>`)
}

@(test)
test_short_duration :: proc(t: ^testing.T) {
	testing.expect_value(t, short_duration(-3), "0 s")
	testing.expect_value(t, short_duration(59), "59 s")
	testing.expect_value(t, short_duration(3599), "59 min")
	testing.expect_value(t, short_duration(7500), "2 h 5 min")
	testing.expect_value(t, short_duration(3 * 86400 + 4 * 3600), "3 d 4 h")
}

@(test)
test_same_origin :: proc(t: ^testing.T) {
	testing.expect(t, same_origin("same-origin", "", "orcjo.example.com"))
	testing.expect(t, !same_origin("cross-site", "https://orcjo.example.com", "orcjo.example.com"))
	testing.expect(t, !same_origin("same-site", "", "orcjo.example.com"))
	testing.expect(t, same_origin("", "http://orcjo.example.com:8080", "orcjo.example.com:8080"))
	testing.expect(t, !same_origin("", "https://evil.example.com", "orcjo.example.com"))
	testing.expect(t, !same_origin("", "null", "orcjo.example.com"))
	testing.expect(t, same_origin("", "", "orcjo.example.com")) // not a browser
}

@(test)
test_forwarded_client :: proc(t: ^testing.T) {
	testing.expect_value(t, forwarded_client("127.0.0.1", true, "203.0.113.9, 198.51.100.7"), "198.51.100.7")
	testing.expect_value(t, forwarded_client("127.0.0.1", true, "nonsense"), "127.0.0.1")
	testing.expect_value(t, forwarded_client("127.0.0.1", true, ""), "127.0.0.1")
	testing.expect_value(t, forwarded_client("192.0.2.4", false, "203.0.113.9"), "192.0.2.4") // not our proxy
}

@(test)
test_web_config :: proc(t: ^testing.T) {
	getenv :: proc(key: string) -> string {return "/var/lib/orcjo" if key == "STATE_DIRECTORY" else "x"}
	no_state :: proc(key: string) -> string {return "" if key == "STATE_DIRECTORY" else "x"}
	base := "[forgejo]\nurl = x\ntoken_env = T\n[provider.p]\ntype = proxmox\nurl = https://a:8006/\ntoken_id_env = T\ntoken_secret_env = T\n[pool.a]\nlabels = a\ntemplates = n:1\n"
	load :: proc(base, web: string, getenv: proc(key: string) -> string) -> (Config, string) {
		return config_load(strings.concatenate({base, web}, context.temp_allocator), getenv, context.temp_allocator)
	}
	cfg, err := load(base, "", getenv)
	testing.expect_value(t, err, "")
	testing.expect(t, !cfg.web.enabled)
	cfg, err = load(base, "[web]\nlisten = 127.0.0.1:8080 ; local\nurl = https://orcjo.example.com/\n", getenv)
	testing.expect_value(t, err, "")
	testing.expect(t, cfg.web.enabled && cfg.web.listen.port == 8080 && is_loopback(cfg.web.listen.address))
	testing.expect_value(t, cfg.web.url, "https://orcjo.example.com")
	testing.expect_value(t, cfg.web.data_dir, "/var/lib/orcjo")
	testing.expect(t, cfg.web.history_days == 90 && cfg.web.metrics_token == "")
	cfg, err = load(base, "[web]\nlisten = 127.0.0.1:80\nhistory_days = 7\nmetrics_token_env = M\n", getenv)
	testing.expect(t, err == "" && cfg.web.history_days == 7 && cfg.web.metrics_token == "x", err)
	for bad in ([][2]string{{"[web]\nlisten = 8080\n", "ADDRESS:PORT"}, {"[web]\nlisten = 127.0.0.1\n", "ADDRESS:PORT"}, {"[web]\nurl = https://x\n", "listen is required"}, {"[web]\nlisten = 127.0.0.1:80\nurl = x.com\n", "url must start"}, {"[web]\nlisten = 127.0.0.1:80\nhistory_days = 0\n", "at least 1"}}) {
		_, err = load(base, bad[0], getenv)
		testing.expectf(t, strings.contains(err, bad[1]), "want %q in %q", bad[1], err)
	}
	_, err = load(base, "[web]\nlisten = 127.0.0.1:80\n", no_state)
	testing.expect(t, strings.contains(err, "data_dir is required"), err)
}

@(private = "file")
NOW :: i64(1_800_000_000)
@(private = "file")
PW :: "correct horse battery"

@(test)
test_auth_setup_and_sessions :: proc(t: ^testing.T) {
	a, err := auth_open(":memory:")
	testing.expect_value(t, err, "")
	defer auth_close(&a)
	testing.expect_value(t, len(a.setup_code), 16)

	_, problem := auth_setup(&a, "c", "wrong", "admin", PW, PW, NOW)
	testing.expect(t, strings.contains(problem, "setup code"), problem)
	code := strings.clone(a.setup_code, context.temp_allocator)
	_, problem = auth_setup(&a, "c", code, "admin", "short", "short", NOW)
	testing.expect(t, strings.contains(problem, "at least 12"), problem)
	_, problem = auth_setup(&a, "c", code, "admin", PW, "other", NOW)
	testing.expect(t, strings.contains(problem, "not the same"), problem)
	_, problem = auth_setup(&a, "c", code, "<admin>", PW, PW, NOW)
	testing.expect(t, strings.contains(problem, "user name"), problem)
	token: string
	token, problem = auth_setup(&a, "c", code, "admin", PW, PW, NOW)
	testing.expect_value(t, problem, "")
	_, problem = auth_setup(&a, "c", code, "second", PW, PW, NOW)
	testing.expect(t, strings.contains(problem, "already done"), problem) // the code works once

	s, ok := session_find(&a, token, NOW)
	testing.expect(t, ok && s.user == "admin")
	_, ok = session_find(&a, "", NOW)
	testing.expect(t, !ok)
	_, ok = session_find(&a, s.token_hash, NOW)
	testing.expect(t, !ok, "what the database holds is no token")

	// In use, a session outlives SESSION_IDLE, but not SESSION_MAX.
	_, ok = session_find(&a, token, NOW + SESSION_IDLE - 1)
	testing.expect(t, ok)
	_, ok = session_find(&a, token, NOW + SESSION_IDLE + 10)
	testing.expect(t, ok)
	_, ok = session_find(&a, token, NOW + 2 * SESSION_IDLE + 10)
	testing.expect(t, !ok, "idle too long")

	_, problem = auth_login(&a, "c", "admin", "wrong", NOW)
	testing.expect(t, strings.contains(problem, "wrong"), problem)
	_, problem = auth_login(&a, "c", "nobody", PW, NOW)
	testing.expect(t, strings.contains(problem, "wrong"), problem)
	_, problem = auth_login(&a, "c", "admin' OR 1=1 --", PW, NOW)
	testing.expect(t, strings.contains(problem, "wrong"), problem)
	other: string
	other, problem = auth_login(&a, "c", "ADMIN", PW, NOW)
	testing.expect_value(t, problem, "")

	// A new password ends the other sessions and the old password.
	problem = change_password(&a, s, "c", "wrong", "another long password", "another long password", NOW)
	testing.expect(t, strings.contains(problem, "current password"), problem)
	problem = change_password(&a, s, "c", PW, "another long password", "another long password", NOW)
	testing.expect_value(t, problem, "")
	_, ok = session_find(&a, other, NOW)
	testing.expect(t, !ok)
	_, ok = session_find(&a, token, NOW)
	testing.expect(t, ok)
	_, problem = auth_login(&a, "c", "admin", PW, NOW)
	testing.expect(t, problem != "")

	testing.expect_value(t, session_end(&a, s), "")
	_, ok = session_find(&a, token, NOW)
	testing.expect(t, !ok)
}

@(test)
test_auth_limits_failures :: proc(t: ^testing.T) {
	a, err := auth_open(":memory:")
	testing.expect_value(t, err, "")
	defer auth_close(&a)
	_, problem := auth_setup(&a, "c", a.setup_code, "admin", PW, PW, NOW)
	testing.expect_value(t, problem, "")
	for _ in 0 ..< FAILS_MAX {
		_, problem = auth_login(&a, "bad", "admin", "wrong", NOW)
		testing.expect(t, strings.contains(problem, "wrong"), problem)
	}
	_, problem = auth_login(&a, "bad", "admin", PW, NOW)
	testing.expect_value(t, problem, BLOCKED_PROBLEM)
	_, problem = auth_login(&a, "good", "admin", PW, NOW)
	testing.expect_value(t, problem, "") // others are not locked out
	_, problem = auth_login(&a, "bad", "admin", PW, NOW + FAILS_WINDOW)
	testing.expect_value(t, problem, "")
}

@(test)
test_auth_survives_restart_and_setup_file :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	a, err := auth_open(dir)
	testing.expect_value(t, err, "")
	token, problem := auth_setup(&a, "c", a.setup_code, "admin", PW, PW, NOW)
	testing.expect_value(t, problem, "")
	auth_close(&a)
	info, serr := os.stat(fmt.tprintf("%s/orcjo.db", dir), context.temp_allocator)
	testing.expect(t, serr == nil && info.mode == {.Read_User, .Write_User}, "only the owner may read the database")

	a, err = auth_open(dir)
	testing.expect_value(t, err, "")
	testing.expect_value(t, a.setup_code, "")
	_, ok := session_find(&a, token, NOW)
	testing.expect(t, ok, "sessions survive a restart")
	auth_close(&a)

	// Lost password: the setup file opens setup once, and resets the account.
	setup := fmt.tprintf("%s/setup", dir)
	testing.expect(t, os.write_entire_file(setup, "") == nil)
	a, err = auth_open(dir)
	testing.expect_value(t, err, "")
	testing.expect(t, a.setup_code != "")
	_, problem = auth_setup(&a, "c", a.setup_code, "admin", "a brand new password", "a brand new password", NOW)
	testing.expect_value(t, problem, "")
	testing.expect(t, !os.exists(setup))
	_, ok = session_find(&a, token, NOW)
	testing.expect(t, !ok)
	_, problem = auth_login(&a, "c", "admin", "a brand new password", NOW)
	testing.expect_value(t, problem, "")
	auth_close(&a)
}

// ---- pages ----

test_snapshot :: proc() -> Snapshot {
	providers := make([]Provider_View, 2, context.temp_allocator)
	providers[0] = {name = "pve", type = "proxmox", ok_at = time.now(), machines = 3}
	providers[1] = {name = "box", type = "podman", err = `dial <box>: "refused"`}
	pools := make([]Pool_View, 2, context.temp_allocator)
	labels := make([]string, 1, context.temp_allocator)
	labels[0] = "orcjo-<ubuntu>"
	pools[0] = {name = "ubuntu", provider = "pve", provider_ok = true, labels = labels, max = 4, warm_want = 1, jobs = 1, starting = 1, warm = 1, kept = 1}
	pools[1] = {name = "podman", provider = "box", labels = labels, max = 2, failing = true}
	machines := make([]Machine_View, len(Machine_State), context.temp_allocator)
	for s, i in Machine_State {
		machines[i] = {id = "121", provider = "pve", node = "pve1", pool = "ubuntu", state = s, seconds = 75, job_id = 9, repo = "acme/<app>"}
	}
	machines[1].id = ""
	jobs := make([]Job_View, 3, context.temp_allocator)
	jobs[0] = {id = 1, name = "<script>alert(1)</script>", url = "https://git.example.com/r/1", labels = labels}
	jobs[1] = {id = 2, name = "odd", url = "javascript:alert(1)", state = .Retrying}
	jobs[2] = {id = 3, state = .Starting}
	return Snapshot{at = time.now(), forgejo_checked = true, providers = providers, pools = pools, machines = machines, jobs = jobs}
}

@(test)
test_pages_escape_what_comes_from_outside :: proc(t: ^testing.T) {
	cur := test_snapshot()
	s := Shared_Snapshot{cur = &cur, started = time.now(), poll_interval = 5, forgejo_url = "https://git.example.com"}
	page := strings.concatenate({render_overview(&s, time.now()), render_machines(&s, time.now())}, context.temp_allocator)
	for bad in ([]string{"<script", "<box>", "<ubuntu>", "<app>", `href="javascript:`}) {
		testing.expectf(t, !strings.contains(page, bad), "%q is in the page", bad)
	}
	for good in ([]string{"&lt;script&gt;alert(1)", "Provider box does not answer", "A launch in pool podman failed", "4 of 4", "1 failed, kept", "kept for a look", "1 min left", "Job 3", "1 min", "not known, of 2"}) {
		testing.expectf(t, strings.contains(page, good), "%q is not in the page", good)
	}
	testing.expect(t, !strings.contains(page, "Everything is working"))
}

@(test)
test_templates_page :: proc(t: ^testing.T) {
	cur := test_snapshot()
	pools := make([dynamic]string, context.temp_allocator)
	append(&pools, "ubuntu", "<gpu>")
	cur.templates = {
		{id = "9141", provider = "pve", node = "pve3", definition = "fedora-<45>", built = 86400, state = .Used, pools = pools, machines = 2},
		{id = "9137", provider = "pve", node = "pve3", definition = "fedora-<45>", built = 3600, state = .Replaced},
		{id = "localhost/<img>:1", provider = "box", state = .Unused},
	}
	cur.pools[0].no_template = true
	cur.pools[0].definitions = {"pve3:@<win>"}
	s := Shared_Snapshot{cur = &cur, started = time.now(), poll_interval = 5}
	page := render_templates(&s, nil, Zone{}, time.unix(86400 + 7200, 0))
	for bad in ([]string{"<45>", "<gpu>", "<img>", "<win>"}) {
		testing.expectf(t, !strings.contains(page, bad), "%q is in the page", bad)
	}
	for good in ([]string{"<code>@fedora-&lt;45&gt;</code>", "2 Jan, 00:00 <small>2 h 0 min ago</small>", "In use", "Replaced by a newer one", "Not used", `<span class="nowrap">ubuntu</span>, <span class="nowrap">&lt;gpu&gt;</span>`, "not known", `<td class="nowrap">pve, pve3</td><td class="time">`, `<td class="nowrap"><strong>9141</strong>`, "no template is built for pve3:@&lt;win&gt;", "Provider box does not answer", "Times are in UTC"}) {
		testing.expectf(t, strings.contains(page, good), "%q is not in the page", good)
	}
	// The same pool is called out on the overview.
	overview := render_overview(&s, time.now())
	testing.expect(t, strings.contains(overview, "has nothing to make machines from") && strings.contains(overview, "No template") && !strings.contains(overview, "Everything is working"))

	cur.templates = nil
	testing.expect(t, strings.contains(render_templates(&s, nil, Zone{}, time.now()), "No templates."))
}

@(test)
test_overview_says_when_orcjo_is_stuck :: proc(t: ^testing.T) {
	now := time.now()
	s := Shared_Snapshot{started = now, poll_interval = 5}
	testing.expect(t, strings.contains(render_overview(&s, now), "has just started"))
	testing.expect(t, strings.contains(render_overview(&s, time.time_add(now, 2 * time.Minute)), "has not finished its first poll"))
	cur := Snapshot{at = now, forgejo_checked = true}
	s.cur = &cur
	testing.expect(t, strings.contains(render_overview(&s, now), "Everything is working"))
	testing.expect(t, strings.contains(render_overview(&s, time.time_add(now, 2 * time.Minute)), "has not finished a poll for 2 min"))
	cur.forgejo_err = "HTTP 500"
	testing.expect(t, strings.contains(render_overview(&s, now), "cannot read the waiting jobs"))
}

// ---- the server, over TCP ----

@(private = "file")
Test_Server :: struct {
	w:     ^Web,
	ready: sync.Sema,
}

@(private = "file")
request :: proc(t: ^testing.T, s: ^Test_Server, method, path: string, headers := "", body := "", loc := #caller_location) -> string {
	socket, err := net.dial_tcp(s.w.server.endpoint)
	testing.expect(t, err == nil, loc = loc)
	defer net.close(socket)
	text := fmt.tprintf("%s %s HTTP/1.1\r\nHost: orcjo.test\r\nConnection: close\r\nContent-Length: %d\r\n%s\r\n%s", method, path, len(body), headers, body)
	net.send_tcp(socket, transmute([]u8)text)
	b := strings.builder_make(context.temp_allocator)
	buf: [4096]u8
	for {
		n, rerr := net.recv_tcp(socket, buf[:])
		if n <= 0 || rerr != nil {
			break
		}
		strings.write_bytes(&b, buf[:n])
	}
	return strings.to_string(b)
}

@(private = "file")
WEB_TEST_INI :: `[forgejo]
url = https://git.example.com/
token_env = ORCJO_TEST_TOKEN

[provider.p]
type = proxmox
url = https://a:8006/
token_id_env = ORCJO_TEST_TOKEN
token_secret_env = ORCJO_TEST_TOKEN

[pool.a]
labels = a
max = 2   ; keep me
templates = n:1
boot_timeout = 100
`

@(test)
test_web_server :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	s: Test_Server
	err: string
	shared := shared_make({poll_interval = 5})
	s.w, err = web_make({listen = {address = net.IP4_Loopback}, data_dir = ":memory:", metrics_token = "s3cret"}, shared)
	testing.expect_value(t, err, "")
	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	os.set_env("ORCJO_TEST_TOKEN", "x") // the web interface checks a configuration with the real environment
	s.w.file = new(Config_File)
	s.w.file^ = {path = fmt.aprintf("%s/orcjo.ini", dir), text = strings.clone(WEB_TEST_INI), editable = true, supervised = true}
	testing.expect(t, os.write_entire_file(s.w.file.path, WEB_TEST_INI) == nil)
	code := strings.clone(s.w.auth.setup_code)
	th := thread.create_and_start_with_poly_data(&s, proc(s: ^Test_Server) {
		lerr := http.listen(&s.w.server)
		assert(lerr == nil)
		sync.sema_post(&s.ready)
		serr := http.serve(&s.w.server)
		assert(serr == nil)
		http.server_destroy(&s.w.server)
	})
	sync.sema_wait(&s.ready)

	has :: proc(t: ^testing.T, reply, want: string, loc := #caller_location) {
		testing.expectf(t, strings.contains(reply, want), "want %q in:\n%s", want, reply[:min(len(reply), 900)], loc = loc)
	}
	FORM :: "Content-Type: application/x-www-form-urlencoded\r\n"

	// Signed out: only the front pages and the assets.
	for path in ([]string{"/", "/machines", "/jobs", "/jobs/1", "/stats", "/config", "/config/file", "/account"}) {
		r := request(t, &s, "GET", path)
		has(t, r, "HTTP/1.1 303")
		has(t, r, "/login")
	}
	has(t, request(t, &s, "GET", "/", "HX-Request: true\r\n"), "/login")
	has(t, request(t, &s, "GET", "/", "HX-Request: true\r\n"), "HTTP/1.1 401")
	has(t, request(t, &s, "POST", "/account/password", FORM, "old=x"), "HTTP/1.1 303")
	has(t, request(t, &s, "POST", "/config/save", FORM, "text=x"), "/login")
	has(t, request(t, &s, "POST", "/config/restart", FORM), "/login")
	has(t, request(t, &s, "POST", "/logout", FORM), "HTTP/1.1 303")
	has(t, request(t, &s, "GET", "/nothing"), "HTTP/1.1 404")
	has(t, request(t, &s, "GET", "/static/app.css?v=1"), "immutable")
	has(t, request(t, &s, "GET", "/static/..%2fweb.odin"), "HTTP/1.1 404")
	has(t, request(t, &s, "GET", "/login"), "/setup")
	has(t, request(t, &s, "GET", "/setup"), "Content-Security-Policy")

	// Setup signs in.
	has(t, request(t, &s, "POST", "/setup", FORM, "code=nope&name=admin&password=p&repeated=p"), "HTTP/1.1 422")
	form := fmt.tprintf("code=%s&name=admin&password=a+long+enough%%21&repeated=a+long+enough%%21", code)
	has(t, request(t, &s, "POST", "/setup", FORM + "Origin: https://evil.test\r\n", form), "HTTP/1.1 403")
	r := request(t, &s, "POST", "/setup", FORM + "Origin: http://orcjo.test\r\n", form)
	has(t, r, "HTTP/1.1 303")
	has(t, r, "HttpOnly")
	has(t, request(t, &s, "GET", "/setup"), "/login") // closed now

	// Sign out, then in.
	r = request(t, &s, "POST", "/login", FORM, "name=admin&password=a+long+enough%21")
	has(t, r, "HTTP/1.1 303")
	_, _, rest := strings.partition(r, "orcjo=")
	token, _, _ := strings.partition(rest, ";")
	testing.expect_value(t, len(token), 64)
	cookie := fmt.tprintf("Cookie: orcjo=%s\r\n", token)
	r = request(t, &s, "GET", "/", cookie)
	has(t, r, "<!doctype html>")
	has(t, r, `aria-current="page">Overview`)
	has(t, r, "has just started")
	r = request(t, &s, "GET", "/machines", strings.concatenate({cookie, "HX-Request: true\r\n"}, context.temp_allocator))
	has(t, r, "has just started")
	testing.expect(t, !strings.contains(r, "<!doctype"), "htmx gets only the live part")
	has(t, request(t, &s, "GET", "/account", cookie), "Change password")

	// The history.
	_, err = db_run(s.w.auth.db, "INSERT INTO jobs (id, handle, job_id, repo_id, name, pool, provider, warm, seen, launched) VALUES (7, 'a', 1, 1, '<b>', 'lin', 'fk', 0, 100, 100)")
	testing.expect_value(t, err, "")
	r = request(t, &s, "GET", "/jobs?pool=lin&result=nonsense&page=-3", strings.concatenate({cookie, "Cookie: tz=America/Chicago\r\n"}, context.temp_allocator))
	has(t, r, `hx-get="/jobs?pool=lin"`)
	has(t, r, "&lt;b&gt;")
	has(t, r, "America/Chicago")
	has(t, request(t, &s, "GET", "/jobs?repo=a%26b%22", cookie), `hx-get="/jobs?repo=a%26b%22"`)
	has(t, request(t, &s, "GET", "/jobs/7", cookie), "What happened")
	has(t, request(t, &s, "GET", "/jobs/8", cookie), "HTTP/1.1 404")
	has(t, request(t, &s, "GET", "/jobs/x", cookie), "HTTP/1.1 404")
	has(t, request(t, &s, "GET", "/stats?range=24h", cookie), "Most jobs at once")

	post :: proc(t: ^testing.T, s: ^Test_Server, cookie, path, body: string, loc := #caller_location) -> string {
		return request(t, s, "POST", path, strings.concatenate({cookie, FORM}, context.temp_allocator), body, loc)
	}
	// Pausing a pool and removing a machine.
	has(t, request(t, &s, "POST", "/pools/pause", FORM, "pool=ubuntu&paused=1"), "/login")
	has(t, post(t, &s, cookie, "/pools/pause", "pool=ubuntu&paused=1"), "HTTP/1.1 404") // no poll yet
	cur := test_snapshot()
	cur.machines[0].handle = "h<1>"
	{
		sync.guard(&shared.mu)
		shared.cur = &cur
	}
	has(t, post(t, &s, cookie, "/pools/pause", "pool=nonsense&paused=1"), "HTTP/1.1 404")
	has(t, request(t, &s, "POST", "/pools/pause", strings.concatenate({cookie, FORM, "Origin: https://evil.test\r\n"}, context.temp_allocator), "pool=ubuntu&paused=1"), "HTTP/1.1 403")
	has(t, post(t, &s, cookie, "/pools/pause", "pool=ubuntu&paused=1"), "HTTP/1.1 303")
	r = request(t, &s, "GET", "/", cookie)
	has(t, r, "admin paused pool ubuntu 0 s ago")
	has(t, r, "2 still at work")
	has(t, r, "Resume pool ubuntu")
	has(t, request(t, &s, "GET", "/metrics", cookie), `orcjo_pool_paused{pool="ubuntu"} 1`)
	has(t, post(t, &s, cookie, "/pools/pause", "pool=ubuntu&paused=0"), "HTTP/1.1 303")
	r = request(t, &s, "GET", "/", cookie)
	testing.expect(t, !strings.contains(r, "paused pool"))
	has(t, r, "Pause pool ubuntu")

	r = request(t, &s, "GET", "/machines", cookie)
	has(t, r, `/machines/remove?machine=pve%2F121&amp;job=h%3C1%3E"`)
	testing.expect_value(t, strings.count(r, ">Remove</a>"), 3) // the running, the warm and the kept one
	r = request(t, &s, "GET", "/machines/remove?machine=pve%2F121&job=h%3C1%3E", cookie)
	has(t, r, "The job is cut off")
	has(t, r, `name="job" value="h&lt;1&gt;"`)
	has(t, request(t, &s, "GET", "/machines/remove?machine=pve%2F121&job=", cookie), "warm machine of pool ubuntu")
	has(t, request(t, &s, "GET", "/machines/remove?machine=pve%2F121&job=other", cookie), "HTTP/1.1 303")
	has(t, post(t, &s, cookie, "/machines/remove", "machine=pve%2F121&job=other"), "HTTP/1.1 303")
	{
		sync.guard(&shared.mu)
		testing.expect_value(t, len(shared.removals), 0)
	}
	has(t, post(t, &s, cookie, "/machines/remove", "machine=pve%2F121&job=h%3C1%3E"), "HTTP/1.1 303")
	has(t, request(t, &s, "GET", "/machines", cookie), "Being removed")
	{
		sync.guard(&shared.mu)
		testing.expect(t, len(shared.removals) == 1 && shared.removals["pve/121"].user == "admin")
		shared.cur = nil // so the tests below see a daemon that has just started
	}

	// The configuration: a form, its review, and saving it.
	on_disk :: proc(s: ^Test_Server) -> string {
		text, _ := config_read(s.w.file.path)
		return text
	}
	restart_asked :: proc(s: ^Test_Server) -> bool {
		sync.guard(&s.w.shared.mu)
		return s.w.shared.restart_at != {}
	}
	has(t, request(t, &s, "GET", "/config", cookie), "/config/edit?section=pool.a")
	has(t, request(t, &s, "GET", "/config/edit?section=pool.a", cookie), `name="f_max" value="2"`)
	has(t, request(t, &s, "GET", "/config/edit?section=pool.b", cookie), "HTTP/1.1 404")
	has(t, request(t, &s, "GET", "/config/add?kind=provider", cookie), "type=libvirt")
	has(t, request(t, &s, "GET", "/config/file", cookie), "; keep me")
	r = post(t, &s, cookie, "/config/edit", "section=pool.a&f_max=3")
	has(t, r, "HTTP/1.1 200")
	has(t, r, "<del><span>−</span>max = 2   ; keep me</del><ins><span>+</span>max = 3   ; keep me</ins>")
	has(t, r, `<div class="gap">… </div>`) // the section's header is among the lines shown
	has(t, post(t, &s, cookie, "/config/edit", "section=pool.a&f_boot_timeout=200"), `<div class="gap">… [pool.a]</div>`)
	testing.expect(t, !strings.contains(r, "Your password"))
	has(t, post(t, &s, cookie, "/config/edit", "section=pool.a&f_max=many"), "HTTP/1.1 422")
	has(t, post(t, &s, cookie, "/config/edit", "section=pool.a%0A%5Bweb%5D&f_max=3"), "HTTP/1.1 404")
	testing.expect_value(t, on_disk(&s), WEB_TEST_INI)

	// Accounts: administrators make them, and a viewer changes nothing.
	has(t, request(t, &s, "GET", "/accounts"), "/login")
	r = request(t, &s, "GET", "/accounts", cookie)
	has(t, r, "Your account")
	has(t, r, `<a href="/accounts">Accounts</a>`)
	NEW :: "name=%s&role=%s&password=%s&repeated=%s&own=%s"
	has(t, post(t, &s, cookie, "/accounts", fmt.tprintf(NEW, "dev", "viewer", "viewers+only+1", "viewers+only+1", "wrong")), "The password is wrong")
	has(t, post(t, &s, cookie, "/accounts", fmt.tprintf(NEW, "d<v", "viewer", "viewers+only+1", "viewers+only+1", "a+long+enough!")), "HTTP/1.1 422")
	has(t, post(t, &s, cookie, "/accounts", fmt.tprintf(NEW, "dev", "root", "viewers+only+1", "viewers+only+1", "a+long+enough!")), "Choose what the account may do")
	has(t, post(t, &s, cookie, "/accounts", fmt.tprintf(NEW, "dev", "viewer", "short", "short", "a+long+enough!")), "at least 12 characters")
	has(t, post(t, &s, cookie, "/accounts", fmt.tprintf(NEW, "ADMIN", "viewer", "viewers+only+1", "viewers+only+1", "a+long+enough!")), "There is an account ADMIN already")
	has(t, post(t, &s, cookie, "/accounts", fmt.tprintf(NEW, "dev", "viewer", "viewers+only+1", "viewers+only+1", "a+long+enough!")), "HTTP/1.1 303")
	r = request(t, &s, "GET", "/accounts", cookie)
	has(t, r, "not signed in")
	has(t, r, "/accounts/edit?name=dev")
	has(t, request(t, &s, "GET", "/accounts/edit?name=dev", cookie), "Remove this account")
	has(t, request(t, &s, "GET", "/accounts/edit?name=admin", cookie), "HTTP/1.1 303") // not one's own
	has(t, post(t, &s, cookie, "/accounts/edit", "name=admin&role=viewer&own=a+long+enough!"), "change your own account here") // nor this way
	has(t, post(t, &s, cookie, "/accounts/edit", "name=gone&role=viewer&own=a+long+enough!"), "There is no account gone any more")
	sign_in :: proc(t: ^testing.T, s: ^Test_Server, name, password: string, loc := #caller_location) -> string {
		r := request(t, s, "POST", "/login", FORM, fmt.tprintf("name=%s&password=%s", name, password), loc)
		_, _, rest := strings.partition(r, "orcjo=")
		token, _, _ := strings.partition(rest, ";")
		return fmt.tprintf("Cookie: orcjo=%s\r\n", token)
	}
	dev := sign_in(t, &s, "dev", "viewers+only+1")
	{
		sync.guard(&shared.mu)
		shared.cur = &cur
		clear(&shared.removals)
	}
	for path in ([]string{"/", "/machines", "/templates", "/jobs", "/jobs/7", "/stats", "/account", "/metrics"}) {
		r = request(t, &s, "GET", path, dev)
		has(t, r, "HTTP/1.1 200")
		testing.expectf(t, strings.count(r, `method="post"`) == (0 if path == "/metrics" else 2 if path == "/account" else 1), "%s: %s", path, r) // signing out, and the password
		testing.expectf(t, !strings.contains(r, "/config") && !strings.contains(r, `"/accounts"`) && !strings.contains(r, "remove?"), "%s: %s", path, r)
	}
	for path in ([]string{"/config", "/config/edit?section=pool.a", "/config/add", "/config/file", "/config/version/1", "/accounts", "/accounts/edit?name=admin", "/machines/remove?machine=pve%2F121&job=h%3C1%3E", "/templates/remove?template=x", "/templates/back?template=x"}) {
		r = request(t, &s, "GET", path, dev)
		has(t, r, "HTTP/1.1 403")
		has(t, r, "Only administrators can do this")
		testing.expect(t, !strings.contains(r, "keep me"))
	}
	for path in ([]string{"/pools/pause", "/machines/remove", "/templates/build", "/templates/builds/stop", "/templates/remove", "/templates/back", "/config/edit", "/config/review", "/config/save", "/config/restart", "/accounts", "/accounts/edit"}) {
		has(t, post(t, &s, dev, path, "pool=ubuntu&paused=1&machine=pve%2F121&job=h%3C1%3E&name=dev&role=admin&own=viewers+only+1"), "HTTP/1.1 403")
	}
	{
		sync.guard(&shared.mu)
		testing.expect(t, len(shared.removals) == 0 && len(shared.paused) == 0 && shared.restart_at == {})
		shared.cur = nil
	}
	// Another role counts at once; a new password ends the sessions.
	has(t, post(t, &s, cookie, "/accounts/edit", "name=dev&role=admin&own=wrong"), "The password is wrong")
	has(t, request(t, &s, "GET", "/config", dev), "HTTP/1.1 403")
	has(t, post(t, &s, cookie, "/accounts/edit", "name=dev&role=admin&own=a+long+enough!"), "HTTP/1.1 303")
	has(t, request(t, &s, "GET", "/config", dev), "HTTP/1.1 200")
	// Also for a request whose body arrives after the change: an administrator's when it began.
	{
		body := "name=later&role=admin&password=viewers+only+3&repeated=viewers+only+3&own=viewers+only+1"
		socket, derr := net.dial_tcp(s.w.server.endpoint)
		testing.expect(t, derr == nil)
		defer net.close(socket)
		net.send_tcp(socket, transmute([]u8)fmt.tprintf("POST /accounts HTTP/1.1\r\nHost: orcjo.test\r\nConnection: close\r\nContent-Length: %d\r\n%s%s\r\n", len(body), FORM, dev))
		time.sleep(100 * time.Millisecond)
		has(t, post(t, &s, cookie, "/accounts/edit", "name=dev&role=viewer&own=a+long+enough!"), "HTTP/1.1 303")
		net.send_tcp(socket, transmute([]u8)body)
		buf: [4096]u8
		n, _ := net.recv_tcp(socket, buf[:])
		has(t, string(buf[:n]), "HTTP/1.1 403")
		testing.expect(t, !strings.contains(request(t, &s, "GET", "/accounts", cookie), "later"))
	}
	has(t, post(t, &s, cookie, "/accounts/edit", "name=dev&role=viewer&password=viewers+only+2&repeated=viewers+only+2&own=a+long+enough!"), "HTTP/1.1 303")
	has(t, request(t, &s, "GET", "/", dev), "/login")
	dev = sign_in(t, &s, "dev", "viewers+only+2")
	has(t, request(t, &s, "GET", "/", dev), "HTTP/1.1 200")
	has(t, post(t, &s, cookie, "/accounts/edit", "name=dev&remove=1&own=a+long+enough!"), "HTTP/1.1 303")
	has(t, request(t, &s, "GET", "/", dev), "/login")
	has(t, request(t, &s, "GET", "/accounts", cookie), "Your account")

	save :: proc(base, text: string, password := "") -> string {
		return fmt.tprintf("base=%s&text=%s&password=%s", text_id(base), url_escape_string(text), url_escape_string(password))
	}
	three := ini_set(WEB_TEST_INI, "pool.a", "max", "3")
	has(t, post(t, &s, cookie, "/config/save", save("another", three)), "changed in the meantime")
	has(t, post(t, &s, cookie, "/config/save", save(WEB_TEST_INI, ini_set(WEB_TEST_INI, "pool.a", "max", "-1"))), "HTTP/1.1 422")
	evil := ini_set(WEB_TEST_INI, "forgejo", "url", "https://evil.test/")
	has(t, post(t, &s, cookie, "/config/review", fmt.tprintf("text=%s", url_escape_string(evil))), "Your own password")
	has(t, post(t, &s, cookie, "/config/save", save(WEB_TEST_INI, evil)), "HTTP/1.1 422")
	has(t, post(t, &s, cookie, "/config/save", save(WEB_TEST_INI, evil, "wrong")), "HTTP/1.1 422")
	has(t, request(t, &s, "POST", "/config/save", strings.concatenate({cookie, FORM, "Origin: https://evil.test\r\n"}, context.temp_allocator), save(WEB_TEST_INI, three)), "HTTP/1.1 403")
	testing.expect_value(t, on_disk(&s), WEB_TEST_INI)
	testing.expect(t, !restart_asked(&s))

	has(t, post(t, &s, cookie, "/config/save", save(WEB_TEST_INI, three)), "HTTP/1.1 303")
	testing.expect_value(t, on_disk(&s), three)
	testing.expect(t, restart_asked(&s))
	has(t, request(t, &s, "GET", "/config", cookie), "OrcJo is restarting")
	has(t, request(t, &s, "GET", "/", cookie), "has just started")
	old, _ := config_read(fmt.tprintf("%s.old", s.w.file.path))
	testing.expect_value(t, old, WEB_TEST_INI)
	has(t, request(t, &s, "GET", "/config/version/1", cookie), "max = 2   ; keep me</ins>") // going back
	has(t, request(t, &s, "GET", "/config/version/9", cookie), "HTTP/1.1 404")
	moved := ini_set(three, "forgejo", "url", "https://new.example.com/")
	has(t, post(t, &s, cookie, "/config/save", save(three, moved, "a long enough!")), "HTTP/1.1 303")
	testing.expect_value(t, on_disk(&s), moved)

	// The metrics.
	has(t, request(t, &s, "GET", "/metrics"), "HTTP/1.1 401")
	has(t, request(t, &s, "GET", "/metrics", "Authorization: Bearer wrong\r\n"), "HTTP/1.1 401")
	has(t, request(t, &s, "GET", "/metrics", "Authorization: Bearer s3cret\r\n"), "orcjo_start_time_seconds")
	has(t, request(t, &s, "GET", "/metrics", cookie), "version=0.0.4")
	has(t, request(t, &s, "POST", "/account/password", strings.concatenate({cookie, FORM}, context.temp_allocator), "old=x&password=y&repeated=y"), "current password is wrong")
	has(t, request(t, &s, "POST", "/login", FORM, strings.repeat("x", 2 * CONFIG_MAX + 1, context.temp_allocator)), "HTTP/1.1 413")
	has(t, request(t, &s, "POST", "/logout", cookie), "/login")
	has(t, request(t, &s, "GET", "/", cookie), "/login")

	http.shutdown(&s.w.server)
	thread.join(th)
	thread.destroy(th)
	auth_close(&s.w.auth)
}
