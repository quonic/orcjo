package orcjo

// The web interface's HTTP side: the server, its routes, sign-in and request checks. Only
// this file and cache_server.odin use core:http/server. The pages themselves are in web_pages.odin, accounts and
// sessions in auth.odin, and what the pages show comes from snapshot.odin.
//
// One thread runs the server and every handler, so handlers need no locks among themselves. It has
// no TLS: put a reverse proxy in front of it (docs/web.md).

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:hash"
import "core:log"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
import http "core:http/server"

Web :: struct {
	cfg:    Web_Config,
	auth:   Auth, // its database also has the history
	shared: ^Shared_Snapshot,
	history: ^History, // only for its metrics; nil if there is none
	file:   ^Config_File,
	zone:   Zone, // the time zone of the last request
	router: http.Router,
	server: http.Server,
	transport: proc(req: Http_Request) -> (Http_Response, string), // to Forgejo, when someone signs in with it
}

// Web_Request is attached to every request.
Web_Request :: struct {
	w:       ^Web,
	session: Session, // set for pages that need a signed-in user
	form:    map[string]string, // the fields of a POST
}

// web_start opens the database and starts the web thread. If that fails OrcJo runs on without a
// web interface: jobs matter more.
web_start :: proc(d: ^Daemon) {
	w, err := web_make(d.cfg.web, shared_make(d.cfg))
	if err != "" {
		log.errorf("web: %s; going on without the web interface", err)
		return
	}
	d.shared = w.shared
	if d.history, err = history_open(d.cfg); err != "" {
		log.errorf("history: %s; going on without a job history", err)
	}
	w.history = d.history
	w.file = &d.file
	if err = config_note_version(w.auth.db, d.file.text, "", unix_now()); err != "" {
		log.errorf("web: remembering this version of the configuration: %s", err)
	}
	if err = pauses_load(w.auth.db, w.shared, d.cfg.pools); err != "" {
		log.errorf("web: reading which pools are paused: %s", err)
	}
	if w.auth.setup_code != "" {
		log.warnf("web: to make an account, open %s/setup and enter the setup code %s", web_address(w.cfg), w.auth.setup_code)
	}
	if !is_loopback(w.cfg.listen.address) {
		log.warnf("web: listening on %s without TLS: passwords cross the network in the clear unless a reverse proxy on this host is the only one that can reach it", net.endpoint_to_string(w.cfg.listen, context.temp_allocator))
	}
	thread.create_and_start_with_poly_data(w, web_run, self_cleanup = true)
}

web_make :: proc(cfg: Web_Config, shared: ^Shared_Snapshot) -> (w: ^Web, err: string) {
	auth: Auth
	if auth, err = auth_open(cfg.data_dir, forgejo_login_rules(cfg.login)); err != "" {
		return
	}
	w = new(Web)
	w.cfg = cfg
	w.auth = auth
	w.shared = shared
	w.transport = http_do
	web_routes(w)
	handlers := make([]http.Handler, 2)
	handlers[0] = http.handler(w, web_request)
	handlers[1] = http.router(&w.router)
	w.server = http.server_make({
		address      = cfg.listen.address,
		port         = cfg.listen.port,
		thread_count = 1,
		handlers     = handlers,
		body_limits  = {max_size = 2 * CONFIG_MAX}, // url-encoded, a configuration grows
	})
	return w, ""
}

@(private = "file")
web_run :: proc(w: ^Web) {
	context.logger = g_logger
	address := net.endpoint_to_string(w.cfg.listen) // the server frees the temp allocator as it goes
	defer delete(address)
	if err := http.listen(&w.server); err != nil {
		log.errorf("web: cannot listen on %s: %v; going on without the web interface", address, err)
		return
	}
	defer http.server_destroy(&w.server)
	log.infof("web: listening on %s", address)
	if err := http.serve(&w.server); err != nil {
		log.errorf("web: serving on %s: %v; going on without the web interface", address, err)
	}
}

web_address :: proc(cfg: Web_Config) -> string {
	if cfg.url != "" {
		return cfg.url
	}
	return fmt.tprintf("http://%s", net.endpoint_to_string(cfg.listen, context.temp_allocator))
}

is_loopback :: proc(a: net.Address) -> bool {
	switch v in a {
	case net.IP4_Address:
		return v[0] == 127
	case net.IP6_Address:
		return v == net.IP6_Loopback
	}
	return false
}

// ---- routes ----

@(private = "file")
Page_Handler :: proc(ctx: ^http.Ctx, rq: ^Web_Request)

@(private = "file")
web_routes :: proc(w: ^Web) {
	r := &w.router
	r^ = http.router_make()
	open_page :: proc(r: ^http.Router, path: string, $page: Page_Handler) {
		http.route_get(r, path, proc(ctx: ^http.Ctx) {page(ctx, http.context_get(ctx, Web_Request))})
	}
	open_form :: proc(r: ^http.Router, path: string, $page: Page_Handler) {
		http.route_post(r, path, http.body_parser, read_form, proc(ctx: ^http.Ctx) {page(ctx, http.context_get(ctx, Web_Request))})
	}
	user_page :: proc(r: ^http.Router, path: string, $page: Page_Handler) {
		http.route_get(r, path, need_user, proc(ctx: ^http.Ctx) {page(ctx, http.context_get(ctx, Web_Request))})
	}
	// Forms look twice who it is: before the body, so that strangers can't send one, and after it,
	// because others are served while it arrives, and the account may have changed or gone.
	user_form :: proc(r: ^http.Router, path: string, $page: Page_Handler) {
		http.route_post(r, path, need_user, http.body_parser, read_form, need_user, proc(ctx: ^http.Ctx) {page(ctx, http.context_get(ctx, Web_Request))})
	}
	admin_page :: proc(r: ^http.Router, path: string, $page: Page_Handler) {
		http.route_get(r, path, need_user, need_admin, proc(ctx: ^http.Ctx) {page(ctx, http.context_get(ctx, Web_Request))})
	}
	admin_form :: proc(r: ^http.Router, path: string, $page: Page_Handler) {
		http.route_post(r, path, need_user, need_admin, http.body_parser, read_form, need_user, need_admin, proc(ctx: ^http.Ctx) {page(ctx, http.context_get(ctx, Web_Request))})
	}

	// Anyone.
	http.route_get(r, "/static/:name", serve_asset)
	open_page(r, "/metrics", metrics_page) // asks for a token or a session itself
	open_page(r, "/login", login_page)
	open_form(r, "/login", login_submit)
	open_page(r, "/login/forgejo", forgejo_login_page)
	open_page(r, FORGEJO_CALLBACK, forgejo_callback_page)
	open_page(r, "/setup", setup_page)
	open_form(r, "/setup", setup_submit)
	// Everyone who is signed in. Nothing here may change anything but their own account and session.
	user_page(r, "/", overview_page)
	user_page(r, "/machines", machines_page)
	user_page(r, "/templates", templates_page)
	user_page(r, "/templates/builds/:handle", build_page)
	user_page(r, "/jobs", jobs_page)
	user_page(r, "/jobs/:id", job_page)
	user_page(r, "/stats", stats_page)
	user_page(r, "/account", account_page)
	user_form(r, "/account/password", password_submit)
	user_form(r, "/logout", logout_submit)
	// Administrators.
	admin_form(r, "/templates/build", template_build_submit)
	admin_form(r, "/templates/builds/stop", build_stop_submit)
	admin_page(r, "/templates/remove", template_remove_page)
	admin_form(r, "/templates/remove", template_remove_submit)
	admin_page(r, "/templates/back", template_back_page)
	admin_form(r, "/templates/back", template_back_submit)
	admin_page(r, "/machines/remove", machine_remove_page)
	admin_form(r, "/machines/remove", machine_remove_submit)
	admin_form(r, "/pools/pause", pool_pause_submit)
	admin_page(r, "/config", config_page)
	admin_page(r, "/config/edit", config_edit_page)
	admin_page(r, "/config/add", config_add_page)
	admin_form(r, "/config/edit", config_edit_submit)
	admin_page(r, "/config/file", config_file_page)
	admin_page(r, "/config/version/:id", config_version_page)
	admin_form(r, "/config/review", config_review_submit)
	admin_form(r, "/config/save", config_save_submit)
	admin_form(r, "/config/restart", config_restart_submit)
	admin_page(r, "/accounts", accounts_page)
	admin_form(r, "/accounts", account_add_submit)
	admin_page(r, "/accounts/edit", account_edit_page)
	admin_form(r, "/accounts/edit", account_edit_submit)
}

// web_request runs before the router, for every request.
@(private = "file")
web_request :: proc(data: rawptr, ctx: ^http.Ctx, next: []http.Handler) {
	w := (^Web)(data)
	http.set_header(ctx, "Content-Security-Policy", "default-src 'none'; script-src 'self'; style-src 'self'; img-src 'self'; connect-src 'self'; form-action 'self'; base-uri 'none'; frame-ancestors 'none'")
	http.set_header(ctx, "X-Content-Type-Options", "nosniff")
	http.set_header(ctx, "Referrer-Policy", "same-origin")
	http.set_header(ctx, "Cache-Control", "no-store")

	#partial switch ctx.req.line.method {
	case .Get, .Head:
	case:
		if !same_origin(http.get_header(ctx, "Sec-Fetch-Site"), http.get_header(ctx, "Origin"), http.get_header(ctx, "Host")) {
			respond_text(ctx, .Forbidden, "This request came from another site.\n")
			return
		}
	}
	if _, err := http.context_add(ctx, Web_Request{w = w}); err != nil {
		respond_text(ctx, .Internal_Server_Error, "Out of memory.\n")
		return
	}
	http.handle(next, ctx)
}

// same_origin says whether a request that changes something comes from OrcJo's own pages. Browsers
// send Sec-Fetch-Site over https and to localhost, and Origin with every POST. A request with
// neither is not from a browser, so it carries no one else's cookie.
same_origin :: proc(fetch_site, origin, host: string) -> bool {
	if fetch_site != "" {
		return fetch_site == "same-origin" || fetch_site == "none"
	}
	if origin == "" {
		return true
	}
	_, sep, origin_host := strings.partition(origin, "://")
	return sep != "" && strings.equal_fold(origin_host, host)
}

// need_user lets signed-in users through and sends everyone else to the sign-in page.
@(private = "file")
need_user :: proc(ctx: ^http.Ctx, next: []http.Handler) {
	rq := http.context_get(ctx, Web_Request)
	s, ok := session_find(&rq.w.auth, http.get_cookie(ctx, cookie_name(rq.w.cfg)), unix_now())
	if !ok {
		redirect(ctx, "/login")
		return
	}
	rq.session = s
	http.handle(next, ctx)
}

// need_admin refuses viewers. It comes after need_user.
@(private = "file")
need_admin :: proc(ctx: ^http.Ctx, next: []http.Handler) {
	rq := http.context_get(ctx, Web_Request)
	if rq.session.admin {
		http.handle(next, ctx)
		return
	}
	if is_htmx(ctx) { // a page that was open when the account became a viewer's
		redirect(ctx, "/")
		return
	}
	ctx.res.status = .Forbidden
	http.respond_html(ctx, render_page(rq.session, {title = "For administrators", live = `<p class="notice">Only administrators can do this. Your account is a viewer's: it can look, but not change anything.</p>`}))
}

@(private = "file")
read_form :: proc(ctx: ^http.Ctx, next: []http.Handler) {
	rq := http.context_get(ctx, Web_Request)
	body, ok := http.body_parser_collect(ctx)
	if ok {
		rq.form, ok = http.body_url_encoded(string(body), http.transaction_allocator(ctx))
	}
	if !ok {
		respond_text(ctx, .Bad_Request, "The form could not be read.\n")
		return
	}
	http.handle(next, ctx)
}

// ---- helpers ----

@(private = "file")
unix_now :: proc() -> i64 {
	return time.time_to_unix(time.now())
}

@(private = "file")
is_htmx :: proc(ctx: ^http.Ctx) -> bool {
	return http.get_header(ctx, "HX-Request") == "true"
}

// redirect moves the browser to another page, also when htmx asked for a part of this one.
@(private = "file")
redirect :: proc(ctx: ^http.Ctx, path: string) {
	if is_htmx(ctx) {
		ctx.res.status = .Unauthorized if path == "/login" else .OK
		http.set_header(ctx, "HX-Redirect", path)
	} else {
		ctx.res.status = .See_Other
		http.set_header(ctx, "Location", path)
	}
	http.respond(ctx)
}

@(private = "file")
respond_text :: proc(ctx: ^http.Ctx, status: http.Status, text: string) {
	ctx.res.status = status
	http.respond_plain(ctx, text)
}

// respond_page sends a page, with status 422 if it shows a problem with the form sent.
@(private = "file")
respond_page :: proc(ctx: ^http.Ctx, page: string, problem := "") {
	ctx.res.status = .OK if problem == "" else .Unprocessable_Content
	http.respond_html(ctx, page)
}

// cookie_name: browsers only accept a __Host- cookie if it is https-only and bound to this host.
@(private = "file")
cookie_name :: proc(cfg: Web_Config) -> string {
	return "__Host-orcjo" if strings.has_prefix(cfg.url, "https://") else "orcjo"
}

@(private = "file")
set_session_cookie :: proc(ctx: ^http.Ctx, cfg: Web_Config, token: string) {
	set_cookie(ctx, cfg, cookie_name(cfg), token, SESSION_MAX)
}

// login_cookie_name: the cookie that keeps a sign-in with Forgejo together (forgejo_login.odin).
@(private = "file")
login_cookie_name :: proc(cfg: Web_Config) -> string {
	return strings.concatenate({cookie_name(cfg), "-login"}, context.temp_allocator)
}

// set_cookie gives the browser a cookie, or with value = "" takes it away.
@(private = "file")
set_cookie :: proc(ctx: ^http.Ctx, cfg: Web_Config, name, value: string, seconds: int) {
	c := http.Cookie {
		name         = name,
		value        = value,
		path         = "/",
		http_only    = true,
		secure       = strings.has_prefix(cfg.url, "https://"),
		same_site    = .Lax,
		max_age_secs = seconds if value != "" else 0,
	}
	if err := http.set_cookie(ctx, c); err != nil {
		log.errorf("web: setting the cookie %s: %v", name, err)
	}
}

// client_address is who to count failed sign-ins against. A reverse proxy on this host adds the
// address it got the request from to the end of X-Forwarded-For; from anyone else the header
// means nothing.
@(private = "file")
client_address :: proc(ctx: ^http.Ctx) -> string {
	peer := http.remote_endpoint(ctx)
	return forwarded_client(net.address_to_string(peer.address, context.temp_allocator), is_loopback(peer.address), http.get_header(ctx, "X-Forwarded-For"))
}

forwarded_client :: proc(peer: string, from_proxy: bool, forwarded: string) -> string {
	if from_proxy && forwarded != "" {
		last := strings.trim_space(forwarded[strings.last_index_byte(forwarded, ',') + 1:])
		if net.parse_address(last) != nil {
			return last
		}
	}
	return peer
}

// ---- handlers ----

@(private = "file")
login_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	if rq.w.auth.setup_code != "" && rq.w.auth.rules == "" && !auth_has_users(&rq.w.auth) {
		redirect(ctx, "/setup")
		return
	}
	respond_page(ctx, render_login("", "", rq.w.auth.rules != ""))
}

@(private = "file")
forgejo_login_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	if rq.w.auth.rules == "" {
		redirect(ctx, "/login")
		return
	}
	address, cookie := forgejo_login_start(rq.w.cfg.login)
	set_cookie(ctx, rq.w.cfg, login_cookie_name(rq.w.cfg), cookie, FORGEJO_LOGIN_AGE)
	redirect(ctx, address)
}

// forgejo_callback_page is where Forgejo sends the browser back to.
@(private = "file")
forgejo_callback_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	w := rq.w
	if w.auth.rules == "" {
		redirect(ctx, "/login")
		return
	}
	client, now := client_address(ctx), unix_now()
	verifier, ours := forgejo_login_verifier(http.get_cookie(ctx, login_cookie_name(w.cfg)), http.query_get(ctx, "state"))
	set_cookie(ctx, w.cfg, login_cookie_name(w.cfg), "", 0) // it is good for one try
	token, problem: string
	switch {
	case !ours:
		problem = "That took too long, or it did not begin here. Please try again."
	case http.query_get(ctx, "error") == "access_denied":
		problem = "You did not let OrcJo know who you are in Forgejo."
	case http.query_get(ctx, "code") == "":
		log.warnf("web: signing in with Forgejo from %s: it says %q", client, truncate(http.query_get(ctx, "error"), 100))
		problem = "Forgejo did not sign you in."
	case:
		user: Forgejo_User
		// Each try makes this thread wait for Forgejo, so one address has only so many.
		if user, problem = auth_forgejo_ask(&w.auth, client, w.cfg.login, w.transport, http.query_get(ctx, "code"), verifier, now); problem != "" {
			break
		}
		if admin, allowed := forgejo_login_role(w.cfg.login, user); allowed {
			if token, problem = auth_forgejo(&w.auth, client, user, admin, now); problem == "" {
				if old, found := session_find(&w.auth, http.get_cookie(ctx, cookie_name(w.cfg)), now); found {
					session_end(&w.auth, old)
				}
			}
		} else {
			problem = auth_forgejo_refuse(&w.auth, client, user)
		}
	}
	if problem != "" {
		respond_page(ctx, render_login("", problem, true), problem)
		return
	}
	set_session_cookie(ctx, w.cfg, token)
	redirect(ctx, "/")
}

@(private = "file")
login_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	token, problem := auth_login(&rq.w.auth, client_address(ctx), rq.form["name"], rq.form["password"], unix_now())
	if problem != "" {
		respond_page(ctx, render_login(rq.form["name"], problem, rq.w.auth.rules != ""), problem)
		return
	}
	set_session_cookie(ctx, rq.w.cfg, token)
	redirect(ctx, "/")
}

@(private = "file")
setup_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	if rq.w.auth.setup_code == "" {
		redirect(ctx, "/login")
		return
	}
	respond_page(ctx, render_setup("", ""))
}

@(private = "file")
setup_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	f := rq.form
	token, problem := auth_setup(&rq.w.auth, client_address(ctx), f["code"], f["name"], f["password"], f["repeated"], unix_now())
	if problem != "" {
		respond_page(ctx, render_setup(f["name"], problem), problem)
		return
	}
	set_session_cookie(ctx, rq.w.cfg, token)
	redirect(ctx, "/")
}

@(private = "file")
logout_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	if problem := session_end(&rq.w.auth, rq.session); problem != "" {
		respond_text(ctx, .Internal_Server_Error, problem)
		return
	}
	set_session_cookie(ctx, rq.w.cfg, "")
	redirect(ctx, "/login")
}

@(private = "file")
account_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	respond_page(ctx, render_account(rq.session, "", http.query_get(ctx, "changed") == "1"))
}

@(private = "file")
password_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	f := rq.form
	if problem := change_password(&rq.w.auth, rq.session, client_address(ctx), f["old"], f["password"], f["repeated"], unix_now()); problem != "" {
		respond_page(ctx, render_account(rq.session, problem, false), problem)
		return
	}
	redirect(ctx, "/account?changed=1")
}

@(private = "file")
accounts_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	send_accounts(ctx, rq, {})
}

@(private = "file")
send_accounts :: proc(ctx: ^http.Ctx, rq: ^Web_Request, f: Account_Form) {
	now := unix_now()
	list, err := accounts_list(&rq.w.auth, now)
	if err != "" {
		log.errorf("web: reading the accounts: %s", err)
		respond_text(ctx, .Internal_Server_Error, "The accounts cannot be read. OrcJo's log says why.\n")
		return
	}
	send_page(ctx, rq, accounts_view(list, rq.session, f, now), f.problem)
}

@(private = "file")
account_add_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	f := rq.form
	if problem := account_add(&rq.w.auth, rq.session, client_address(ctx), f["own"], f["name"], f["role"], f["password"], f["repeated"], unix_now()); problem != "" {
		send_accounts(ctx, rq, {name = f["name"], role = f["role"], problem = problem, adding = true})
		return
	}
	redirect(ctx, "/accounts")
}

@(private = "file")
account_edit_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	send_account(ctx, rq, {name = http.query_get(ctx, "name")})
}

@(private = "file")
send_account :: proc(ctx: ^http.Ctx, rq: ^Web_Request, f: Account_Form) {
	list, err := accounts_list(&rq.w.auth, unix_now())
	if err != "" {
		log.errorf("web: reading the accounts: %s", err)
	}
	for account in list {
		if account.name == f.name && account.name != rq.session.user {
			send_page(ctx, rq, account_view(account, rq.session, f), f.problem)
			return
		}
	}
	if f.problem != "" {
		send_accounts(ctx, rq, {problem = f.problem})
		return
	}
	redirect(ctx, "/accounts") // gone, or their own
}

@(private = "file")
account_edit_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	f := rq.form
	problem: string
	if f["remove"] != "" {
		problem = account_remove(&rq.w.auth, rq.session, client_address(ctx), f["own"], f["name"], unix_now())
	} else {
		problem = account_change(&rq.w.auth, rq.session, client_address(ctx), f["own"], f["name"], f["role"], f["password"], f["repeated"], unix_now())
	}
	if problem != "" {
		send_account(ctx, rq, {name = f["name"], role = f["role"], problem = problem})
		return
	}
	redirect(ctx, "/accounts")
}

@(private = "file")
overview_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	live: string
	{
		sync.guard(&rq.w.shared.mu)
		live = render_overview(rq.w.shared, time.now(), !rq.session.admin)
	}
	live_page(ctx, rq, {menu = .Overview, title = "Overview", path = "/", live = live})
}

@(private = "file")
machines_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	live: string
	{
		sync.guard(&rq.w.shared.mu)
		live = render_machines(rq.w.shared, time.now(), !rq.session.admin)
	}
	live_page(ctx, rq, {menu = .Machines, title = "Machines", path = "/machines", live = live})
}

@(private = "file")
templates_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	zone := request_zone(ctx, rq.w)
	builds, err := builds_recent(rq.w.auth.db, 20)
	if err != "" {
		log.errorf("web: reading the builds: %s", err)
	}
	live: string
	{
		sync.guard(&rq.w.shared.mu)
		live = render_templates(rq.w.shared, builds, zone, time.now(), !rq.session.admin)
	}
	live_page(ctx, rq, {menu = .Templates, title = "Templates", path = "/templates", fixed = templates_intro(!rq.session.admin), live = live})
}

@(private = "file")
template_build_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	s := rq.w.shared
	definition, provider, node := rq.form["definition"], rq.form["provider"], rq.form["node"]
	{
		sync.guard(&s.mu)
		t, found := target_find(s, definition, provider, node)
		if !found {
			respond_text(ctx, .Not_Found, "OrcJo builds no such template.\n")
			return
		}
		// Not once a restart is on its way: the build would be cut off, or hold the restart up.
		if t.building == "" && s.restart_at == {} {
			log.infof("web: %q asks for a build of template %s on %s%s from %s", rq.session.user, definition, provider, on_node(node), client_address(ctx))
			build_ask(s, definition, provider, node, rq.session.user)
		}
	}
	redirect(ctx, "/templates")
}

@(private = "file")
build_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	b, output, found, err := build_find(rq.w.auth.db, http.route_param(ctx, "handle"))
	if err != "" {
		log.errorf("web: reading a build: %s", err)
		respond_text(ctx, .Internal_Server_Error, "The builds cannot be read. OrcJo's log says why.\n")
		return
	}
	if !found {
		respond_text(ctx, .Not_Found, "There is no such build. One that has just started shows up after OrcJo's next poll.\n")
		return
	}
	zone := request_zone(ctx, rq.w)
	page: Page
	{
		sync.guard(&rq.w.shared.mu)
		page = build_view(rq.w.shared, b, output, zone, time.now(), !rq.session.admin)
	}
	if page.path == "" && is_htmx(ctx) {
		// It has ended: load the page anew, so that it stops asking.
		redirect(ctx, fmt.tprintf("/templates/builds/%s", b.handle))
		return
	}
	live_page(ctx, rq, page)
}

@(private = "file")
build_stop_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	s := rq.w.shared
	if rq.form["all"] != "" {
		n: int
		{
			sync.guard(&s.mu)
			n = builds_stop_all(s, rq.session.user)
		}
		if n > 0 {
			log.infof("web: %q stops every template build from %s", rq.session.user, client_address(ctx))
		}
		redirect(ctx, "/config")
		return
	}
	handle := rq.form["handle"]
	{
		sync.guard(&s.mu)
		if _, running := target_of(s, handle); running {
			log.infof("web: %q stops template build %s from %s", rq.session.user, handle, client_address(ctx))
			build_stop_ask(s, handle, rq.session.user)
		}
	}
	for c in handle {
		if !strings.contains_rune("0123456789abcdef", c) {
			redirect(ctx, "/templates")
			return
		}
	}
	redirect(ctx, fmt.tprintf("/templates/builds/%s", handle))
}

@(private = "file")
template_remove_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	zone := request_zone(ctx, rq.w)
	page: Page
	found: bool
	{
		sync.guard(&rq.w.shared.mu)
		page, found = template_removal_view(rq.w.shared, http.query_get(ctx, "template"), zone)
	}
	if !found { // in use again, or gone
		redirect(ctx, "/templates")
		return
	}
	send_page(ctx, rq, page)
}

@(private = "file")
template_back_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	zone := request_zone(ctx, rq.w)
	page: Page
	found: bool
	{
		sync.guard(&rq.w.shared.mu)
		page, found = template_back_view(rq.w.shared, http.query_get(ctx, "template"), zone)
	}
	if !found { // set aside already, or there is none to go back to
		redirect(ctx, "/templates")
		return
	}
	send_page(ctx, rq, page)
}

// template_back_submit sets a template aside, or with again=1 takes that back.
@(private = "file")
template_back_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	s := rq.w.shared
	key := rq.form["template"]
	reject := rq.form["again"] == ""
	{
		sync.guard(&s.mu)
		if t, found := template_find(s, key); found && (t.rejected if !reject else can_go_back(s, t)) {
			log.infof("web: %q %s template %s from %s", rq.session.user, "sets aside" if reject else "uses again", key, client_address(ctx))
			template_mark_ask(s, key, rq.session.user, reject)
		}
	}
	redirect(ctx, "/templates")
}

@(private = "file")
template_remove_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	s := rq.w.shared
	key := rq.form["template"]
	{
		sync.guard(&s.mu)
		if _, found := removable_template_find(s, key); found {
			log.infof("web: %q removes template %s from %s", rq.session.user, key, client_address(ctx))
			template_removal_ask(s, key, rq.session.user)
		}
	}
	redirect(ctx, "/templates")
}

@(private = "file")
machine_remove_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	key, handle := http.query_get(ctx, "machine"), http.query_get(ctx, "job")
	page: Page
	found: bool
	{
		sync.guard(&rq.w.shared.mu)
		page, found = removal_view(rq.w.shared, key, handle)
	}
	if !found { // done in the meantime
		redirect(ctx, "/machines")
		return
	}
	send_page(ctx, rq, page)
}

@(private = "file")
machine_remove_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	s := rq.w.shared
	key, handle := rq.form["machine"], rq.form["job"]
	found: bool
	{
		sync.guard(&s.mu)
		_, found = removable_machine(s, key, handle)
	}
	if found {
		log.infof("web: %q removes machine %s from %s", rq.session.user, key, client_address(ctx))
		removal_ask(s, key, handle, rq.session.user)
	}
	redirect(ctx, "/machines")
}

@(private = "file")
pool_pause_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	s := rq.w.shared
	pool, paused := rq.form["pool"], rq.form["paused"] == "1"
	known: bool
	{
		sync.guard(&s.mu)
		known = s.cur != nil && pool_view(s.cur.pools, pool) != nil
	}
	if !known {
		respond_text(ctx, .Not_Found, "There is no such pool.\n")
		return
	}
	if err := pause_set(rq.w.auth.db, s, pool, rq.session.user, paused, unix_now()); err != "" {
		log.errorf("web: pausing pool %s: %s", pool, err)
		respond_text(ctx, .Internal_Server_Error, "The database can't be written. OrcJo's log says why.\n")
		return
	}
	log.infof("web: %q %s pool %s from %s", rq.session.user, "paused" if paused else "resumed", pool, client_address(ctx))
	redirect(ctx, "/")
}

@(private = "file")
jobs_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	f := Job_Filter{result = http.query_get(ctx, "result"), pool = http.query_get(ctx, "pool"), repo = http.query_get(ctx, "repo")}
	if page, ok := strconv.parse_int(http.query_get(ctx, "page"), 10); ok {
		f.page = clamp(page, 0, 100_000)
	}
	page, err := jobs_view(rq.w.auth.db, f, request_zone(ctx, rq.w), unix_now())
	history_page(ctx, rq, page, err)
}

@(private = "file")
job_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	id, ok := strconv.parse_i64(http.route_param(ctx, "id"), 10)
	page: Page
	err: string
	if ok {
		page, ok, err = job_view(rq.w.auth.db, id, request_zone(ctx, rq.w), unix_now())
	}
	if err == "" && !ok {
		respond_text(ctx, .Not_Found, "There is no such job in the history.\n")
		return
	}
	history_page(ctx, rq, page, err)
}

@(private = "file")
stats_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	page, err := stats_view(rq.w.auth.db, http.query_get(ctx, "range"), request_zone(ctx, rq.w), unix_now())
	history_page(ctx, rq, page, err)
}

@(private = "file")
history_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request, page: Page, err: string) {
	if err != "" {
		log.errorf("web: reading the history: %s", err)
		respond_text(ctx, .Internal_Server_Error, "The job history cannot be read. OrcJo's log says why.\n")
		return
	}
	live_page(ctx, rq, page)
}

// ---- configuration ----

@(private = "file")
env :: proc(key: string) -> string {
	return os.get_env(key, context.temp_allocator)
}

@(private = "file")
send_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request, page: Page, problem := "") {
	respond_page(ctx, render_page(rq.session, page), problem)
}

@(private = "file")
config_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	versions, err := config_versions(rq.w.auth.db, 20)
	if err != "" {
		log.errorf("web: reading the configuration's versions: %s", err)
	}
	note: string
	building := strings.builder_make(context.temp_allocator)
	{
		sync.guard(&rq.w.shared.mu)
		note = restart_note(rq.w.shared)
		builds_notice(&building, rq.w.shared)
	}
	live_page(ctx, rq, config_view(config_state(rq.w.file), note, strings.to_string(building), versions, env, request_zone(ctx, rq.w)))
}

@(private = "file")
send_form :: proc(ctx: ^http.Ctx, rq: ^Web_Request, c: Config_State, f: Config_Form) {
	page, ok := form_view(c, f)
	if !ok {
		respond_text(ctx, .Not_Found, "The configuration has no such section.\n")
		return
	}
	send_page(ctx, rq, page, f.problem)
}

@(private = "file")
config_edit_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	send_form(ctx, rq, config_state(rq.w.file), {section = http.query_get(ctx, "section")})
}

@(private = "file")
config_add_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	section := "pool."
	switch http.query_get(ctx, "kind") {
	case "provider": section = "provider."
	case "template": section = "template."
	}
	send_form(ctx, rq, config_state(rq.w.file), {section = section, adding = true, type = http.query_get(ctx, "type")})
}

@(private = "file")
config_edit_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	c := config_state(rq.w.file)
	f := Config_Form{section = rq.form["section"], adding = rq.form["adding"] != "", name = rq.form["name"], type = rq.form["type"], sent = rq.form}
	text: string
	if text, f.problem = form_apply(c, f); f.problem == "" && rq.form["remove"] == "" {
		if _, err := config_try(text, env); err != "" {
			f.problem = fmt.tprintf("OrcJo could not start with this: %s", err)
		}
	}
	if f.problem != "" {
		send_form(ctx, rq, c, f)
		return
	}
	send_review(ctx, rq, c, {text = text, title = "Review the change"})
}

@(private = "file")
config_file_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	c := config_state(rq.w.file)
	send_page(ctx, rq, file_view(c, c.text, c.read_err))
}

@(private = "file")
config_review_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	c := config_state(rq.w.file)
	text := normal_text(rq.form["text"])
	problem := config_text_problem(text)
	if problem == "" {
		if _, err := config_try(text, env); err != "" {
			problem = fmt.tprintf("OrcJo could not start with this: %s", err)
		}
	}
	if problem != "" {
		send_page(ctx, rq, file_view(c, text, problem), problem)
		return
	}
	send_review(ctx, rq, c, {text = text, title = "Review the change"})
}

config_text_problem :: proc(text: string) -> string {
	if len(text) > CONFIG_MAX {
		return "That is too large for a configuration."
	}
	if strings.contains(text, "\x00") || !utf8.valid_string(text) {
		return "That is not text."
	}
	return ""
}

@(private = "file")
send_review :: proc(ctx: ^http.Ctx, rq: ^Web_Request, c: Config_State, r: Config_Review) {
	page: Page
	{
		sync.guard(&rq.w.shared.mu)
		page = review_view(c, r, rq.session, rq.w.shared, env)
	}
	send_page(ctx, rq, page, r.problem)
}

@(private = "file")
config_version_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	id, _ := strconv.parse_i64(http.route_param(ctx, "id"), 10)
	v, found, err := config_version(rq.w.auth.db, id)
	if err != "" {
		log.errorf("web: reading a version of the configuration: %s", err)
	}
	if !found {
		respond_text(ctx, .Not_Found, "There is no such version.\n")
		return
	}
	send_review(ctx, rq, config_state(rq.w.file), {text = v.text, title = version_title(v, request_zone(ctx, rq.w))})
}

// config_save_submit trusts nothing from the review page: it checks the text again, and that the
// file is still the one that was compared with.
@(private = "file")
config_save_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	w := rq.w
	c := config_state(w.file)
	text := normal_text(rq.form["text"])
	problem := config_text_problem(text)
	if problem == "" {
		if _, err := config_try(text, env); err != "" {
			problem = fmt.tprintf("OrcJo could not start with this: %s", err)
		}
	}
	building: bool
	{
		sync.guard(&w.shared.mu)
		building = builds_active(w.shared) > 0
	}
	switch {
	case problem != "":
	case building:
		problem = "A template is being built. The configuration can be saved when that is done, or stopped."
	case c.read_err != "" || rq.form["base"] != text_id(c.text):
		problem = "The file was changed in the meantime. See below what your version changes now."
	case config_needs_password(c.text, text):
		problem = confirm_password(&w.auth, rq.session, client_address(ctx), rq.form["password"], unix_now())
	}
	if problem == "" && text != c.text {
		if problem = config_save(w.file.path, c.text, text); problem != "" {
			log.errorf("web: %s", problem)
		}
	}
	if problem != "" {
		send_review(ctx, rq, c, {text = text, title = "Review the change", problem = problem})
		return
	}
	log.infof("web: %q changed the configuration from %s", rq.session.user, client_address(ctx))
	// First what was there, in case it was changed on the server since the start.
	err := config_note_version(w.auth.db, c.text, "", unix_now())
	if err == "" {
		err = config_note_version(w.auth.db, text, rq.session.user, unix_now())
	}
	if err != "" {
		log.errorf("web: remembering this version of the configuration: %s", err)
	}
	restart(w)
	redirect(ctx, "/config")
}

@(private = "file")
config_restart_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	// With a mistake in the file OrcJo would end and not come back.
	building: bool
	{
		sync.guard(&rq.w.shared.mu)
		building = builds_active(rq.w.shared) > 0
	}
	if c := config_state(rq.w.file); c.read_err == "" && !building {
		if _, err := config_try(c.text, env); err == "" {
			log.infof("web: %q asked for a restart from %s", rq.session.user, client_address(ctx))
			restart(rq.w)
		}
	}
	redirect(ctx, "/config")
}

@(private = "file")
restart :: proc(w: ^Web) {
	if w.file.supervised {
		sync.guard(&w.shared.mu)
		restart_request(w.shared)
	}
}

// live_page sends a page that keeps itself up to date: htmx asks for the same address again and
// gets only the part that changes.
@(private = "file")
live_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request, page: Page) {
	http.set_header(ctx, "Vary", "HX-Request, Cookie")
	if is_htmx(ctx) {
		http.respond_html(ctx, page.live)
	} else {
		http.respond_html(ctx, render_page(rq.session, page))
	}
}

// request_zone: the browser's time zone, which app.js puts in a cookie; UTC without one.
@(private = "file")
request_zone :: proc(ctx: ^http.Ctx, w: ^Web) -> Zone {
	zone_use(&w.zone, http.get_cookie(ctx, "tz"))
	return w.zone
}

// metrics_page answers a monitoring system that sends the metrics token, and signed-in users.
@(private = "file")
metrics_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	w := rq.w
	if !token_matches(http.get_header(ctx, "Authorization"), w.cfg.metrics_token) {
		if _, ok := session_find(&w.auth, http.get_cookie(ctx, cookie_name(w.cfg)), unix_now()); !ok {
			http.set_header(ctx, "WWW-Authenticate", `Bearer realm="OrcJo metrics"`)
			respond_text(ctx, .Unauthorized, "Send the metrics token, or sign in.\n")
			return
		}
	}
	b := strings.builder_make(0, 16 * 1024, context.temp_allocator)
	{
		sync.guard(&w.shared.mu)
		write_gauges(&b, w.shared)
	}
	if w.history != nil {
		sync.guard(&w.history.mu)
		write_counters(&b, &w.history.metrics)
	}
	http.set_header(ctx, "Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	http.respond_bytes(ctx, b.buf[:])
}

// token_matches: whether an Authorization header carries the token. Without a token, none does.
token_matches :: proc(header, token: string) -> bool {
	scheme, _, sent := strings.partition(header, " ")
	if token == "" || !strings.equal_fold(scheme, "Bearer") {
		return false
	}
	return crypto.compare_constant_time(transmute([]u8)strings.trim_space(sent), transmute([]u8)token) == 1
}

// ---- files built into the program ----

Asset :: struct {
	name, type: string,
	data:       []u8,
}

@(rodata)
assets := [?]Asset {
	{"app.css", "text/css; charset=utf-8", #load("web/app.css")},
	{"app.js", "text/javascript; charset=utf-8", #load("web/app.js")},
	{"htmx.min.js", "text/javascript; charset=utf-8", #load("web/htmx.min.js")}, // 4.0.2
	{"icon.svg", "image/svg+xml", #load("web/icon.svg")},
}

// asset_version goes into the assets' addresses, so browsers may keep them until they change.
asset_version: string

@(init, private = "file")
init_asset_version :: proc "contextless" () {
	context = runtime.default_context()
	sum: u32
	for a in assets {
		sum = hash.crc32(a.data, sum)
	}
	asset_version = fmt.aprintf("%08x", sum)
}

@(private = "file")
serve_asset :: proc(ctx: ^http.Ctx) {
	name := http.route_param(ctx, "name")
	for a in assets {
		if a.name == name {
			http.set_header(ctx, "Content-Type", a.type)
			http.set_header(ctx, "Cache-Control", "public, max-age=31536000, immutable")
			http.respond_bytes(ctx, a.data)
			return
		}
	}
	respond_text(ctx, .Not_Found, "Not found.\n")
}
