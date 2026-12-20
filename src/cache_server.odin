package orcjo

// The HTTP side of `orcjo --cache-server` (cache.odin): the part of GitHub's cache protocol that
// actions/cache uses with a server that is not GitHub's. One thread runs the server and every
// handler. It has no TLS.
//
//	GET   /PASS/_apis/artifactcache/cache?keys=A,B&version=V  -> 200 {archiveLocation, cacheKey} or 204
//	POST  /PASS/_apis/artifactcache/caches     {key, version, cacheSize} -> {cacheId}
//	PATCH /PASS/_apis/artifactcache/caches/ID  a piece, with Content-Range; several at once
//	POST  /PASS/_apis/artifactcache/caches/ID  all pieces are sent
//	GET   /PASS/_apis/artifactcache/artifacts/ID
//
// A job whose request fails goes on without the cache, with a warning in its log.

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import http "core:http/server"

CACHE_PIECE_MAX :: 256 * 1024 * 1024 // bytes of one PATCH; actions/cache sends 32 MB

Cache_Server :: struct {
	store:  Cache_Store,
	router: http.Router,
	server: http.Server,
}

// Cache_Request is attached to every request that has a valid pass.
@(private = "file")
Cache_Request :: struct {
	c:     ^Cache_Server,
	who:   Cache_Pass,
	pass:  string, // as in the URL
	// A PATCH that comes in.
	id:    i64,
	start: i64,
	at:    i64, // where the next bytes go
	end:   i64, // exclusive
	fault: http.Status, // .OK while there is none
}

// cache_serve runs the cache server. It only returns if it can't.
cache_serve :: proc(cfg: Cache_Server_Config) -> (err: string) {
	c := new(Cache_Server)
	if err = cache_open(&c.store, cfg, time.time_to_unix(time.now())); err != "" {
		return
	}
	cache_server_make(c)
	if lerr := http.listen(&c.server); lerr != nil {
		return fmt.tprintf("cannot listen on %s: %v", net.endpoint_to_string(cfg.listen, context.temp_allocator), lerr)
	}
	used: i64
	if used, err = db_int(c.store.db, "SELECT coalesce(sum(size), 0) FROM entries"); err != "" {
		return
	}
	log.infof("cache server: listening on %s, %s of %s used, data in %s", net.endpoint_to_string(cfg.listen, context.temp_allocator), size_text(used), size_text(cfg.max_size), cfg.data_dir)
	if serr := http.serve(&c.server); serr != nil {
		return fmt.tprintf("serving: %v", serr)
	}
	return ""
}

@(private = "file")
size_text :: proc(bytes: i64) -> string {
	if bytes < CACHE_GB {
		return fmt.tprintf("%.1f MB", f64(bytes) / 1e6)
	}
	return fmt.tprintf("%.1f GB", f64(bytes) / 1e9)
}

cache_server_make :: proc(c: ^Cache_Server) {
	c.router = http.router_make()
	r := &c.router
	BASE :: "/:pass/_apis/artifactcache"
	http.route_get(r, "/", proc(ctx: ^http.Ctx) {http.respond_plain(ctx, "OrcJo cache server\n")}) // OrcJo asks whether it is there
	http.route_get(r, BASE + "/cache", cache_auth, cache_get_lookup)
	http.route_post(r, BASE + "/caches", cache_auth, http.body_parser, cache_post_reserve)
	http.route_patch(r, BASE + "/caches/:id", cache_auth, cache_patch_piece)
	http.route_post(r, BASE + "/caches/:id", cache_auth, http.body_parser, cache_post_commit)
	http.route_get(r, BASE + "/artifacts/:id", cache_auth, cache_get_archive)
	http.route_head(r, BASE + "/artifacts/:id", cache_auth, cache_get_archive)
	handlers := make([]http.Handler, 2)
	handlers[0] = http.handler(c, proc(data: rawptr, ctx: ^http.Ctx, next: []http.Handler) {
		if _, err := http.context_add(ctx, Cache_Request{c = (^Cache_Server)(data), fault = .OK}); err != nil {
			cache_refuse(ctx, .Internal_Server_Error)
			return
		}
		http.handle(next, ctx)
	})
	handlers[1] = http.router(&c.router)
	c.server = http.server_make({
		address      = c.store.cfg.listen.address,
		port         = c.store.cfg.listen.port,
		thread_count = 1,
		handlers     = handlers,
		body_limits  = {max_size = CACHE_PIECE_MAX},
	})
}

@(private = "file")
cache_auth :: proc(ctx: ^http.Ctx, next: []http.Handler) {
	rq := http.context_get(ctx, Cache_Request)
	rq.pass = http.route_param(ctx, "pass")
	ok: bool
	if rq.who, ok = cache_pass_read(rq.pass, rq.c.store.cfg.key, time.time_to_unix(time.now())); !ok {
		cache_refuse(ctx, .Forbidden)
		return
	}
	http.handle(next, ctx)
}

@(private = "file")
cache_refuse :: proc(ctx: ^http.Ctx, status: http.Status) {
	ctx.res.status = status
	http.respond(ctx)
}

@(private = "file")
cache_json :: proc(ctx: ^http.Ctx, v: any) {
	ctx.res.status = .OK
	if err := http.respond_json(ctx, v); err != nil {
		log.errorf("cache: writing an answer: %v", err)
	}
}

// cache_trouble answers a request that can't be done.
@(private = "file")
cache_trouble :: proc(ctx: ^http.Ctx, refusal: Cache_Refusal, err: string) {
	if err != "" {
		log.errorf("cache: %s", err)
	}
	switch refusal {
	case .None, .Failed: cache_refuse(ctx, .Internal_Server_Error)
	case .Bad_Request: cache_refuse(ctx, .Bad_Request)
	case .Not_Found: cache_refuse(ctx, .Not_Found)
	case .Too_Big: cache_refuse(ctx, .Payload_Too_Large)
	case .Busy: cache_refuse(ctx, .Too_Many_Requests)
	}
}

@(private = "file")
cache_side :: proc(who: Cache_Pass) -> string {
	return fmt.tprintf("repository %d", who.repo) if who.pr == 0 else fmt.tprintf("repository %d, pull request %d", who.repo, who.pr)
}

@(private = "file")
cache_get_lookup :: proc(ctx: ^http.Ctx) {
	rq := http.context_get(ctx, Cache_Request)
	keys := strings.split(http.query_get(ctx, "keys"), ",", context.temp_allocator)
	version := http.query_get(ctx, "version")
	if len(keys) > CACHE_KEYS_MAX || version == "" {
		cache_refuse(ctx, .Bad_Request)
		return
	}
	for key in keys {
		if key == "" || len(key) > CACHE_TEXT_MAX {
			cache_refuse(ctx, .Bad_Request)
			return
		}
	}
	e, err := cache_find(&rq.c.store, rq.who, keys, version, time.time_to_unix(time.now()))
	if err != "" {
		cache_trouble(ctx, .Failed, err)
		return
	}
	if e.id == 0 {
		log.infof("cache: %s: nothing for %q", cache_side(rq.who), keys[0])
		cache_refuse(ctx, .No_Content)
		return
	}
	log.infof("cache: %s: %q, %s", cache_side(rq.who), e.key, size_text(e.size))
	// The host is what the job itself calls this server.
	scheme := "https" if http.get_header(ctx, "X-Forwarded-Proto") == "https" else "http"
	cache_json(ctx, struct {
		result:          string,
		archiveLocation: string,
		cacheKey:        string,
	}{"hit", fmt.tprintf("%s://%s/%s/_apis/artifactcache/artifacts/%d", scheme, http.get_header(ctx, "Host"), rq.pass, e.id), e.key})
}

@(private = "file")
cache_post_reserve :: proc(ctx: ^http.Ctx) {
	rq := http.context_get(ctx, Cache_Request)
	Ask :: struct {
		key:       string,
		version:   string,
		cacheSize: i64,
	}
	ask: Ask
	body, ok := http.body_parser_collect(ctx)
	if !ok || len(body) > 16 * 1024 || json.unmarshal(body, &ask, allocator = context.temp_allocator) != nil {
		cache_refuse(ctx, .Bad_Request)
		return
	}
	id, refusal, err := cache_reserve(&rq.c.store, rq.who, ask.key, ask.version, ask.cacheSize, time.now())
	if refusal != .None {
		if refusal == .Too_Big || refusal == .Busy {
			log.warnf("cache: %s: %q not saved: %s", cache_side(rq.who), ask.key, fmt.tprintf("it has %s, more than repo_size", size_text(ask.cacheSize)) if refusal == .Too_Big else "too many uploads at once")
		}
		cache_trouble(ctx, refusal, err)
		return
	}
	cache_json(ctx, struct {
		cacheId: i64,
	}{id})
}

@(private = "file")
cache_patch_piece :: proc(ctx: ^http.Ctx) {
	rq := http.context_get(ctx, Cache_Request)
	s := &rq.c.store
	id, _ := strconv.parse_i64(http.route_param(ctx, "id"), 10)
	u := cache_upload(s, rq.who, id)
	if u == nil {
		cache_refuse(ctx, .Not_Found)
		return
	}
	start, last, ok := cache_content_range(http.get_header(ctx, "Content-Range"))
	if !ok {
		cache_refuse(ctx, .Bad_Request)
		return
	}
	if !cache_upload_room(s, u, last + 1) {
		cache_refuse(ctx, .Payload_Too_Large)
		return
	}
	rq.id, rq.start, rq.at, rq.end = id, start, start, last + 1
	http.body(ctx, proc(ctx: ^http.Ctx, body: []byte, is_partial: bool) {
		rq := http.context_get(ctx, Cache_Request)
		// Other requests ran since the last piece: the upload may be gone.
		u := cache_upload(&rq.c.store, rq.who, rq.id)
		if is_partial {
			switch {
			case rq.fault != .OK: // read on, for the connection's sake
			case u == nil: rq.fault = .Not_Found
			case rq.at + i64(len(body)) > rq.end: rq.fault = .Bad_Request
			case:
				if _, err := os.write_at(u.file, body, rq.at); err != nil {
					log.errorf("cache: writing an upload: %v", err)
					rq.fault = .Internal_Server_Error
				}
				rq.at += i64(len(body))
				u.last = time.now()
			}
			return
		}
		if rq.fault == .OK {
			if u == nil {
				rq.fault = .Not_Found
			} else if rq.at != rq.end {
				rq.fault = .Bad_Request
			} else if err := cache_piece_done(u, rq.start, rq.end); err != "" {
				log.errorf("cache: %s", err)
				rq.fault = .Internal_Server_Error
			}
		}
		if rq.fault != .OK {
			cache_refuse(ctx, rq.fault)
			return
		}
		cache_json(ctx, struct {}{})
	})
}

@(private = "file")
cache_post_commit :: proc(ctx: ^http.Ctx) {
	rq := http.context_get(ctx, Cache_Request)
	s := &rq.c.store
	id, _ := strconv.parse_i64(http.route_param(ctx, "id"), 10)
	u := cache_upload(s, rq.who, id)
	if u == nil {
		cache_refuse(ctx, .Not_Found)
		return
	}
	key := strings.clone(u.key, context.temp_allocator)
	size, refusal, err := cache_commit(s, u, time.time_to_unix(time.now()))
	if refusal != .None {
		cache_trouble(ctx, refusal, err)
		return
	}
	log.infof("cache: %s: saved %q, %s", cache_side(rq.who), key, size_text(size))
	cache_json(ctx, struct {}{})
}

@(private = "file")
cache_get_archive :: proc(ctx: ^http.Ctx) {
	rq := http.context_get(ctx, Cache_Request)
	id, _ := strconv.parse_i64(http.route_param(ctx, "id"), 10)
	ok, err := cache_may_read(&rq.c.store, rq.who, id)
	if err != "" {
		cache_trouble(ctx, .Failed, err)
		return
	}
	if !ok {
		cache_refuse(ctx, .Not_Found)
		return
	}
	http.set_header(ctx, "Content-Type", "application/octet-stream")
	http.respond_file_path(ctx, cache_entry_path(&rq.c.store, id))
}
