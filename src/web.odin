package orcjo

// The web interface's HTTP side: the server, its routes, sign-in and request checks. This is the
// only file that uses core:http/server. The pages themselves are in web_pages.odin, accounts and
// sessions in auth.odin, and what the pages show comes from snapshot.odin.
//
// One thread runs the server and every handler, so handlers need no locks among themselves. It has
// no TLS: put a reverse proxy in front of it (docs/web.md).

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:log"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import http "core:http/server"

Web :: struct {
	cfg:    Web_Config,
	auth:   Auth,
	shared: ^Shared_Snapshot,
	router: http.Router,
	server: http.Server,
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
	if auth, err = auth_open(cfg.data_dir); err != "" {
		return
	}
	w = new(Web)
	w.cfg = cfg
	w.auth = auth
	w.shared = shared
	web_routes(w)
	handlers := make([]http.Handler, 2)
	handlers[0] = http.handler(w, web_request)
	handlers[1] = http.router(&w.router)
	w.server = http.server_make({
		address      = cfg.listen.address,
		port         = cfg.listen.port,
		thread_count = 1,
		handlers     = handlers,
		body_limits  = {max_size = 16 * 1024},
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
	user_form :: proc(r: ^http.Router, path: string, $page: Page_Handler) {
		http.route_post(r, path, need_user, http.body_parser, read_form, proc(ctx: ^http.Ctx) {page(ctx, http.context_get(ctx, Web_Request))})
	}

	// Anyone.
	http.route_get(r, "/static/:name", serve_asset)
	open_page(r, "/login", login_page)
	open_form(r, "/login", login_submit)
	open_page(r, "/setup", setup_page)
	open_form(r, "/setup", setup_submit)
	// Signed-in users.
	user_page(r, "/", overview_page)
	user_page(r, "/machines", machines_page)
	user_page(r, "/account", account_page)
	user_form(r, "/account/password", password_submit)
	user_form(r, "/logout", logout_submit)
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
	c := http.Cookie {
		name         = cookie_name(cfg),
		value        = token,
		path         = "/",
		http_only    = true,
		secure       = strings.has_prefix(cfg.url, "https://"),
		same_site    = .Lax,
		max_age_secs = SESSION_MAX if token != "" else 0,
	}
	if err := http.set_cookie(ctx, c); err != nil {
		log.errorf("web: setting the session cookie: %v", err)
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
	if rq.w.auth.setup_code != "" && !auth_has_users(&rq.w.auth) {
		redirect(ctx, "/setup")
		return
	}
	respond_page(ctx, render_login("", ""))
}

@(private = "file")
login_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	token, problem := auth_login(&rq.w.auth, client_address(ctx), rq.form["name"], rq.form["password"], unix_now())
	if problem != "" {
		respond_page(ctx, render_login(rq.form["name"], problem), problem)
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
	respond_page(ctx, render_account(rq.session.user, "", http.query_get(ctx, "changed") == "1"))
}

@(private = "file")
password_submit :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	f := rq.form
	if problem := change_password(&rq.w.auth, rq.session, client_address(ctx), f["old"], f["password"], f["repeated"], unix_now()); problem != "" {
		respond_page(ctx, render_account(rq.session.user, problem, false), problem)
		return
	}
	redirect(ctx, "/account?changed=1")
}

@(private = "file")
overview_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	live_page(ctx, rq, .Overview, render_overview)
}

@(private = "file")
machines_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request) {
	live_page(ctx, rq, .Machines, render_machines)
}

// live_page sends a page that keeps itself up to date: htmx asks for the same address again and
// gets only the part that changes.
@(private = "file")
live_page :: proc(ctx: ^http.Ctx, rq: ^Web_Request, menu: Menu, body: proc(s: ^Shared_Snapshot, now: time.Time) -> string) {
	live: string
	{
		sync.guard(&rq.w.shared.mu)
		live = body(rq.w.shared, time.now())
	}
	http.set_header(ctx, "Vary", "HX-Request")
	if is_htmx(ctx) {
		http.respond_html(ctx, live)
	} else {
		http.respond_html(ctx, render_live_page(rq.session.user, menu, live))
	}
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
