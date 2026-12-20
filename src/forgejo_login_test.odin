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

@(private = "file")
FL_NOW :: i64(1_800_000_000)

@(test)
test_forgejo_login_config :: proc(t: ^testing.T) {
	getenv :: proc(key: string) -> string {return "/var/lib/orcjo" if key == "STATE_DIRECTORY" else "" if key == "NONE" else "s3cret"}
	load :: proc(web: string, getenv: proc(key: string) -> string) -> (Forgejo_Login, string) {
		BASE :: "[forgejo]\nurl = https://git.example.com/\ntoken_env = T\n[provider.p]\ntype = proxmox\nurl = https://a:8006/\ntoken_id_env = T\ntoken_secret_env = T\n[pool.a]\nlabels = a\ntemplates = n:1\n[web]\nlisten = 127.0.0.1:8080\n"
		cfg, err := config_load(strings.concatenate({BASE, web}, context.temp_allocator), getenv, context.temp_allocator)
		return cfg.web.login, err
	}
	URL :: "url = https://orcjo.example.com/\n"
	SECRET :: "forgejo_client_id = abc\nforgejo_client_secret_env = S\n"
	l, err := load(URL, getenv)
	testing.expect(t, err == "" && l.client_id == "" && forgejo_login_rules(l) == "", err)
	l, err = load(URL + SECRET + "forgejo_admins = jim, Acme:owners\nforgejo_viewers = *\n", getenv)
	testing.expect_value(t, err, "")
	testing.expect(t, l.url == "https://git.example.com" && l.callback == "https://orcjo.example.com/login/forgejo/callback" && l.secret == "s3cret" && len(l.admins) == 2 && l.viewers[0] == "*")
	// Another list, another instance or another application: sessions from before end.
	rules := forgejo_login_rules(l)
	testing.expect_value(t, len(rules), 64)
	other := l
	other.admins = l.admins[:1]
	testing.expect(t, forgejo_login_rules(other) != rules)
	other = l
	other.url = "https://git2.example.com"
	testing.expect(t, forgejo_login_rules(other) != rules)
	other = l
	other.admins, other.viewers = l.viewers, l.admins
	testing.expect(t, forgejo_login_rules(other) != rules)
	for bad in ([][2]string {
		{SECRET + "forgejo_admins = jim\n", "[web] url is required"},
		{URL + SECRET, "forgejo_admins or forgejo_viewers is required"},
		{URL + "forgejo_admins = jim\n", "forgejo_client_id is required"},
		{URL + "forgejo_client_id = abc\nforgejo_client_secret_env = NONE\nforgejo_admins = jim\n", "NONE"},
		{URL + "forgejo_client_id = abc\nforgejo_admins = jim\n", "forgejo_client_secret"},
		{URL + SECRET + "forgejo_admins = *\n", "forgejo_admins: expected names"},
		{URL + SECRET + "forgejo_viewers = jim; bob\n", "forgejo_viewers: expected names"},
		{URL + SECRET + "forgejo_viewers = acme:\n", "forgejo_viewers: expected names"},
	}) {
		_, err = load(bad[0], getenv)
		testing.expectf(t, strings.contains(err, bad[1]), "want %q in %q", bad[1], err)
	}

	role :: proc(l: Forgejo_Login, name: string, groups: ..string) -> string {
		admin, allowed := forgejo_login_role(l, {id = 1, name = name, groups = groups})
		return "admin" if admin && allowed else "viewer" if allowed && !admin else "nobody" if !admin else "?"
	}
	l.viewers = {"acme", "ann"}
	testing.expect_value(t, role(l, "Jim"), "admin")
	testing.expect_value(t, role(l, "bob", "acme", "acme:Owners"), "admin")
	testing.expect_value(t, role(l, "bob", "Acme", "Acme:dev"), "viewer")
	testing.expect_value(t, role(l, "ann"), "viewer")
	testing.expect_value(t, role(l, "bob", "other:owners", "acme2"), "nobody")
	testing.expect_value(t, role(l, "bob"), "nobody")
	l.viewers = {"*"}
	testing.expect_value(t, role(l, "bob"), "viewer")
}

@(test)
test_auth_forgejo :: proc(t: ^testing.T) {
	a, err := auth_open(":memory:", "rules-1")
	testing.expect_value(t, err, "")
	defer auth_close(&a)
	code := strings.clone(a.setup_code, context.temp_allocator)
	LONG :: "correct horse battery"
	local, problem := auth_setup(&a, "c", code, "admin", LONG, LONG, FL_NOW)
	testing.expect_value(t, problem, "")
	admin, _ := session_find(&a, local, FL_NOW)
	testing.expect(t, !admin.forgejo)

	token: string
	token, problem = auth_forgejo(&a, "c", {id = 7, name = "jim"}, true, FL_NOW)
	testing.expect_value(t, problem, "")
	jim, ok := session_find(&a, token, FL_NOW)
	testing.expect(t, ok && jim.admin && jim.forgejo && jim.user == "jim (Forgejo)")
	// There is no password that fits, and none can be set.
	for pw in ([]string{"", LONG}) {
		_, problem = auth_login(&a, "c", "jim (Forgejo)", pw, FL_NOW)
		testing.expect(t, strings.contains(problem, "wrong"), problem)
	}
	testing.expect(t, strings.contains(change_password(&a, jim, "c", "", LONG, LONG, FL_NOW), "sign in with Forgejo"))
	testing.expect(t, strings.contains(account_change(&a, admin, "c", LONG, "jim (Forgejo)", "viewer", LONG, LONG, FL_NOW), "signs in with Forgejo"))
	testing.expect(t, strings.contains(account_add(&a, admin, "c", LONG, "bob (Forgejo)", "admin", LONG, LONG, FL_NOW), "user name"))
	// Having signed in just now stands for the password.
	testing.expect_value(t, confirm_password(&a, jim, "c", "", FL_NOW + CONFIRM_FRESH - 1), "")
	testing.expect(t, strings.contains(confirm_password(&a, jim, "c", LONG, FL_NOW + CONFIRM_FRESH), "Sign in again"))
	// The session lasts a day, however much it is used.
	_, ok = session_find(&a, token, FL_NOW + SESSION_FORGEJO - 1)
	testing.expect(t, ok)
	_, ok = session_find(&a, token, FL_NOW + SESSION_FORGEJO)
	testing.expect(t, !ok)

	// The same person under another name is the same account; a role counts at once.
	_, problem = auth_forgejo(&a, "c", {id = 7, name = "james"}, false, FL_NOW)
	testing.expect_value(t, problem, "")
	jim, ok = session_find(&a, token, FL_NOW)
	testing.expect(t, ok && !jim.admin && jim.user == "james (Forgejo)")
	// Someone who takes the name that is free now is someone else.
	_, problem = auth_forgejo(&a, "c", {id = 8, name = "jim"}, true, FL_NOW)
	testing.expect_value(t, problem, "")
	_, problem = auth_forgejo(&a, "c", {id = 9, name = "JAMES"}, true, FL_NOW)
	testing.expect_value(t, problem, "")
	_, ok = session_find(&a, token, FL_NOW)
	testing.expect(t, !ok, "7 was called james, but is not any more")
	list, _ := accounts_list(&a, FL_NOW)
	testing.expect(t, len(list) == 3 && list[0].name == "admin" && !list[0].forgejo && list[1].forgejo && list[2].name == "jim (Forgejo)")

	// Who is no longer let in loses what they had.
	token, _ = auth_forgejo(&a, "c", {id = 8, name = "jim"}, true, FL_NOW)
	testing.expect(t, strings.contains(auth_forgejo_refuse(&a, "c", {id = 8, name = "jim"}), "You are jim in Forgejo"))
	_, ok = session_find(&a, token, FL_NOW)
	testing.expect(t, !ok)
	// Other rules in the configuration end sessions that began under the old ones. Local ones go on.
	token, _ = auth_forgejo(&a, "c", {id = 9, name = "james"}, true, FL_NOW)
	for rules in ([]string{"rules-2", ""}) {
		delete(a.rules)
		a.rules = strings.clone(rules)
		_, ok = session_find(&a, token, FL_NOW)
		testing.expect(t, !ok, rules)
	}
	_, ok = session_find(&a, local, FL_NOW)
	testing.expect(t, ok)
}

// Sessions that other rules ended must not come back with the account's next sign-in: at another Forgejo
// the same id is someone else.
@(test)
test_auth_forgejo_other_rules :: proc(t: ^testing.T) {
	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.temp_allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	a, err := auth_open(dir, "rules-1")
	testing.expect_value(t, err, "")
	old, kept, problem: string
	old, problem = auth_forgejo(&a, "c", {id = 5, name = "mallory"}, false, FL_NOW)
	testing.expect_value(t, problem, "")
	testing.expect(t, a.setup_code != "", "a viewer can't add accounts")
	kept, problem = auth_forgejo(&a, "c", {id = 6, name = "ann"}, true, FL_NOW)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, a.setup_code, "")
	auth_close(&a)

	// The same rules: a restart ends nothing.
	a, err = auth_open(dir, "rules-1")
	testing.expect_value(t, err, "")
	testing.expect_value(t, a.setup_code, "")
	for token in ([]string{old, kept}) {
		_, ok := session_find(&a, token, FL_NOW)
		testing.expect(t, ok)
	}
	auth_close(&a)

	a, err = auth_open(dir, "rules-2")
	testing.expect_value(t, err, "")
	_, problem = auth_forgejo(&a, "c", {id = 5, name = "boss"}, true, FL_NOW)
	testing.expect_value(t, problem, "")
	_, ok := session_find(&a, old, FL_NOW)
	testing.expect(t, !ok)
	auth_close(&a)
	// Nor with the old rules back.
	a, err = auth_open(dir, "rules-1")
	testing.expect_value(t, err, "")
	_, problem = auth_forgejo(&a, "c", {id = 6, name = "ann"}, true, FL_NOW)
	testing.expect_value(t, problem, "")
	_, ok = session_find(&a, kept, FL_NOW)
	testing.expect(t, !ok)
	auth_close(&a)
}

// ---- through the server ----

@(private = "file")
Fl_Fake :: struct {
	mu:       sync.Mutex,
	asked:    int,
	form:     string, // of the request for a token (heap)
	token:    string, // the answers, as JSON
	userinfo: string,
	down:     bool,
}

@(private = "file")
fl: Fl_Fake

@(private = "file")
fl_transport :: proc(req: Http_Request) -> (Http_Response, string) {
	sync.guard(&fl.mu)
	fl.asked += 1
	if fl.down {
		return {}, "Connection refused"
	}
	switch req.url {
	case "https://git.example.com/login/oauth/access_token":
		delete(fl.form, runtime.heap_allocator())
		fl.form = strings.clone(string(req.body), runtime.heap_allocator())
		return {status = 400 if strings.contains(fl.token, "error") else 200, sent = true, body = transmute([]u8)fl.token}, ""
	case "https://git.example.com/login/oauth/userinfo":
		return {status = 200 if req.headers[0] == "Authorization: Bearer tok" else 401, sent = true, body = transmute([]u8)fl.userinfo}, ""
	}
	return {status = 404, sent = true}, ""
}

@(test)
test_web_forgejo_login :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	Server :: struct {
		w:     ^Web,
		ready: sync.Sema,
	}
	s: Server
	err: string
	login := Forgejo_Login{url = "https://git.example.com", callback = "http://orcjo.test/login/forgejo/callback", client_id = "app", secret = "s3cret", admins = {"acme:owners"}, viewers = {"ann"}}
	shared := shared_make({poll_interval = 5})
	s.w, err = web_make({listen = {address = net.IP4_Loopback}, data_dir = ":memory:", login = login}, shared)
	testing.expect_value(t, err, "")
	s.w.transport = fl_transport
	th := thread.create_and_start_with_poly_data(&s, proc(s: ^Server) {
		lerr := http.listen(&s.w.server)
		assert(lerr == nil)
		sync.sema_post(&s.ready)
		serr := http.serve(&s.w.server)
		assert(serr == nil)
	})
	sync.sema_wait(&s.ready)
	get :: proc(s: ^Server, path: string, cookie := "") -> string {
		socket, derr := net.dial_tcp(s.w.server.endpoint)
		if derr != nil {
			return ""
		}
		defer net.close(socket)
		net.send_tcp(socket, transmute([]u8)fmt.tprintf("GET %s HTTP/1.1\r\nHost: orcjo.test\r\nConnection: close\r\n%s%s\r\n", path, "Cookie: " if cookie != "" else "", strings.concatenate({cookie, "\r\n"}, context.temp_allocator) if cookie != "" else ""))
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
	value :: proc(reply, name: string) -> string { // of a cookie that a reply sets
		_, _, rest := strings.partition(reply, fmt.tprintf("%s=", name))
		v, _, _ := strings.partition(rest, ";")
		return v
	}
	has :: proc(t: ^testing.T, reply, want: string, loc := #caller_location) {
		testing.expectf(t, strings.contains(reply, want), "%q is not in %q", want, reply, loc = loc)
	}
	answer :: proc(token, userinfo: string, down := false) {
		sync.guard(&fl.mu)
		fl.token, fl.userinfo, fl.down = token, userinfo, down
	}
	TOKEN :: `{"access_token":"tok","token_type":"bearer"}`
	begin :: proc(t: ^testing.T, s: ^Server, loc := #caller_location) -> (cookie, state: string) {
		r := get(s, "/login/forgejo")
		has(t, r, "HTTP/1.1 303", loc)
		has(t, r, "https://git.example.com/login/oauth/authorize?client_id=app&redirect_uri=http%3A%2F%2Forcjo.test%2Flogin%2Fforgejo%2Fcallback&response_type=code&scope=openid%20profile%20groups&state=", loc)
		has(t, r, "&code_challenge_method=S256", loc)
		v := value(r, "orcjo-login")
		_, _, address := strings.partition(r, "/authorize?")
		address, _, _ = strings.partition(address, "\r\n")
		testing.expect(t, len(v) == 32 + 1 + 64 && strings.contains(r, fmt.tprintf("&state=%s&", v[:32])) && !strings.contains(address, v[33:]), r, loc = loc)
		testing.expect(t, strings.contains(r, "HttpOnly") && strings.contains(r, "SameSite=Lax") && strings.contains(r, "Max-Age=600"), r, loc = loc)
		return fmt.tprintf("orcjo-login=%s", v), v[:32]
	}

	// There is no account yet, but people can sign in, so the sign-in page is there.
	r := get(&s, "/login")
	has(t, r, "HTTP/1.1 200")
	has(t, r, `href="/login/forgejo"`)

	// An administrator, through a team.
	answer(TOKEN, `{"sub":"7","name":"Jim <b>","preferred_username":"jim","email":"j@example.com","groups":["Acme","Acme:owners"]}`)
	cookie, state := begin(t, &s)
	r = get(&s, fmt.tprintf("/login/forgejo/callback?code=c0de&state=%s", state), cookie)
	has(t, r, "HTTP/1.1 303")
	has(t, r, "orcjo-login=; ")
	session := fmt.tprintf("orcjo=%s", value(r, "orcjo"))
	testing.expect(t, len(session) == len("orcjo=") + 64, r)
	{
		sync.guard(&fl.mu)
		testing.expect_value(t, fl.form, fmt.tprintf("grant_type=authorization_code&client_id=app&client_secret=s3cret&code=c0de&redirect_uri=http%%3A%%2F%%2Forcjo.test%%2Flogin%%2Fforgejo%%2Fcallback&code_verifier=%s", cookie[len("orcjo-login=") + 33:]))
	}
	r = get(&s, "/accounts", session)
	has(t, r, "jim (Forgejo)")
	has(t, r, "Your account")
	has(t, r, "sign in with Forgejo again")
	testing.expect(t, !strings.contains(r, `name="own"`), r)
	r = get(&s, "/account", session)
	has(t, r, "You sign in with Forgejo")
	testing.expect(t, !strings.contains(r, `type="password"`), r)

	// Signing in again ends the session before.
	cookie, state = begin(t, &s)
	r = get(&s, fmt.tprintf("/login/forgejo/callback?code=c0de&state=%s", state), fmt.tprintf("%s; %s", cookie, session))
	has(t, r, "HTTP/1.1 303")
	has(t, get(&s, "/", session), "Location: /login")
	session = fmt.tprintf("orcjo=%s", value(r, "orcjo"))
	has(t, get(&s, "/", session), "HTTP/1.1 200")

	// A viewer, with no organizations at all.
	answer(TOKEN, `{"sub":"8","preferred_username":"ann","groups":null}`)
	cookie, state = begin(t, &s)
	r = get(&s, fmt.tprintf("/login/forgejo/callback?code=c0de&state=%s", state), cookie)
	ann := fmt.tprintf("orcjo=%s", value(r, "orcjo"))
	has(t, get(&s, "/", ann), "HTTP/1.1 200")
	has(t, get(&s, "/config", ann), "HTTP/1.1 403")

	// Nobody else.
	answer(TOKEN, `{"sub":"9","preferred_username":"mallory","groups":["evil"]}`)
	cookie, state = begin(t, &s)
	r = get(&s, fmt.tprintf("/login/forgejo/callback?code=c0de&state=%s", state), cookie)
	has(t, r, "HTTP/1.1 422")
	has(t, r, "You are mallory in Forgejo, and OrcJo is not open to you")
	testing.expect(t, !strings.contains(r, "orcjo=") , r)

	// What did not begin in this browser does not reach Forgejo: no cookie, another's state, none.
	asked := fl.asked
	cookie, state = begin(t, &s)
	for try in ([][2]string{{state, ""}, {strings.repeat("0", 32, context.temp_allocator), cookie}, {"", cookie}, {"", "orcjo-login=."}, {state, "orcjo-login="}, {"", "orcjo-login=.abc"}}) {
		r = get(&s, fmt.tprintf("/login/forgejo/callback?code=c0de&state=%s", try[0]), try[1])
		has(t, r, "it did not begin here")
	}
	has(t, get(&s, fmt.tprintf("/login/forgejo/callback?error=access_denied&state=%s", state), cookie), "You did not let OrcJo know")
	has(t, get(&s, fmt.tprintf("/login/forgejo/callback?error=x%%0Ay&state=%s", state), cookie), "Forgejo did not sign you in")
	testing.expect_value(t, fl.asked, asked)

	// Forgejo refuses the code, is down, or says nothing useful. After ten of those it is left alone, and
	// a password can still be tried.
	n := 0
	for bad in ([][2]string{{`{"error":"unauthorized_client","error_description":"client is not authorized"}`, ""}, {"<html>", ""}, {`{"access_token":"a\nb"}`, ""}, {`{"access_token":"other"}`, ""}, {TOKEN, "{}"}, {TOKEN, `{"sub":"0","preferred_username":"jim"}`}, {TOKEN, `{"sub":"+7","preferred_username":"jim"}`}, {TOKEN, `{"sub":"7","preferred_username":"a b"}`}, {TOKEN, `[]`}}) {
		answer(bad[0], bad[1])
		r = get(&s, fmt.tprintf("/login/forgejo/callback?code=c0de&state=%s", state), cookie)
		has(t, r, "Forgejo did not say who you are")
		testing.expect(t, !strings.contains(r, "s3cret"))
		n += 1
	}
	answer("", "", down = true)
	for ; n < FAILS_MAX; n += 1 {
		has(t, get(&s, fmt.tprintf("/login/forgejo/callback?code=c0de&state=%s", state), cookie), "Forgejo did not say who you are")
	}
	asked = fl.asked
	has(t, get(&s, fmt.tprintf("/login/forgejo/callback?code=c0de&state=%s", state), cookie), "Too many failed tries")
	testing.expect_value(t, fl.asked, asked)
	testing.expect(t, !auth_blocked(&s.w.auth, "127.0.0.1", time.time_to_unix(time.now())))

	http.shutdown(&s.w.server)
	thread.join(th)
	thread.destroy(th)
}
