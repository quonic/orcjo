package orcjo

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import http "core:http/server"

@(private = "file")
KEY :: "0123456789abcdef0123456789abcdef"

@(test)
test_cache_pass :: proc(t: ^testing.T) {
	p := Cache_Pass{repo = 5, pr = 7, expires = 1000}
	text := cache_pass_text(p, KEY)
	testing.expect(t, cache_url_valid(strings.concatenate({"http://x/", text, "/"}, context.temp_allocator)), text)
	got, ok := cache_pass_read(text, KEY, 999)
	testing.expect(t, ok && got == p)
	_, ok = cache_pass_read(text, KEY, 1000)
	testing.expect(t, !ok) // over
	_, ok = cache_pass_read(text, "another key of at least 32 characters", 999)
	testing.expect(t, !ok)
	tag := text[strings.last_index_byte(text, '-'):]
	for bad in ([]string{"", "-", "x", "1-1000-5-7", "1-1000-5-7-", "1-1000-5-0", "1-1000-6-7", "1-9999-5-7", "2-1000-5-7", "1-1000-5"}) {
		for end in ([]string{"", tag, tag[:len(tag) - 2], "-zz"}) {
			s := strings.concatenate({bad, end}, context.temp_allocator)
			if s != text {
				_, ok = cache_pass_read(s, KEY, 999)
				testing.expect(t, !ok, s)
			}
		}
	}
}

@(test)
test_cache_pr :: proc(t: ^testing.T) {
	Case :: struct {
		run: Fj_Run,
		pr:  i64,
		ok:  bool,
	}
	for c in ([]Case {
		{{"push", "main", false}, 0, true},
		{{"schedule", "main", false}, 0, true},
		{{"workflow_dispatch", "v1.0", false}, 0, true},
		{{"pull_request", "#108", false}, 108, true},
		{{"pull_request", "#108", true}, 108, true},
		{{"pull_request_target", "#108", true}, 108, true},
		{{"pull_request_review", "#3", false}, 3, true},
		{{"pull_request", "main", false}, 0, false}, // whose?
		{{"pull_request", "#0", false}, 0, false},
		{{"pull_request", "#x", false}, 0, false},
		{{"push", "#108", false}, 0, false}, // a branch with that name
		{{"push", "main", true}, 0, false},
		{{"", "main", false}, 0, false}, // a Forgejo that does not say
	}) {
		pr, ok := cache_pr(c.run)
		testing.expectf(t, ok == c.ok && (!ok || pr == c.pr), "%v: got %d, %v", c.run, pr, ok)
	}
}

@(test)
test_cache_config :: proc(t: ^testing.T) {
	getenv :: proc(key: string) -> string {
		switch key {
		case "K": return KEY
		case "SHORT": return "short-s3cret"
		case "STATE_DIRECTORY": return "/var/lib/orcjo-cache"
		}
		return ""
	}
	context.allocator = context.temp_allocator
	cfg, err := cache_server_config("[cache-server]\nlisten = 0.0.0.0:8090\nkey_env = K\nmax_size = 150\n", getenv)
	testing.expect_value(t, err, "")
	testing.expect(t, cfg.listen.port == 8090 && cfg.data_dir == "/var/lib/orcjo-cache" && cfg.key == KEY && cfg.max_size == 150 * CACHE_GB && cfg.repo_size == 37 * CACHE_GB && cfg.unused_days == 14)
	for bad in ([][2]string {
		{"", "no [cache-server]"},
		{"[cache-server]\nkey_env = K\nmax_size = 1\n", "listen"},
		{"[cache-server]\nlisten = 0.0.0.0:1\nkey_env = SHORT\nmax_size = 1\n", "at least 32"},
		{"[cache-server]\nlisten = 0.0.0.0:1\nkey_env = NONE\nmax_size = 1\n", "is empty"},
		{"[cache-server]\nlisten = 0.0.0.0:1\nkey_env = K\n", "max_size is required"},
		{"[cache-server]\nlisten = 0.0.0.0:1\nkey_env = K\nmax_size = 5\nrepo_size = 6\n", "repo_size"},
		{"[cache-server]\nlisten = 0.0.0.0:1\nkey_env = K\nmax_size = 5\nunused_days = 0\n", "unused_days"},
	}) {
		_, err = cache_server_config(bad[0], getenv)
		testing.expectf(t, strings.contains(err, bad[1]) && !strings.contains(err, "s3cret"), "%q: %q", bad[0], err)
	}
	for c in ([]struct {
		url: string,
		ok:  bool,
	}{{"http://192.168.2.5:8090", true}, {"https://cache.example.com", true}, {"http://[fd00::1]:8090/x", true}, {"cache:8090", false}, {"http://", false}, {"http://a b", false}, {"http://a\"\n  x: y", false}, {"http://u@h", false}}) {
		testing.expect(t, cache_url_valid(c.url) == c.ok, c.url)
	}
}

// ---- the store ----

@(private = "file")
temp_dir :: proc(t: ^testing.T) -> string {
	dir, err := os.make_directory_temp("", "orcjo-cache-*", context.temp_allocator)
	testing.expect(t, err == nil, "no temporary directory")
	return dir
}

// save puts an archive of `size` bytes in, in two pieces, the last one first.
@(private = "file")
save :: proc(t: ^testing.T, s: ^Cache_Store, who: Cache_Pass, key: string, size: i64, at: i64, loc := #caller_location) -> i64 {
	id, refusal, err := cache_reserve(s, who, key, "v", size, time.unix(at, 0))
	testing.expect(t, refusal == .None && err == "", err, loc = loc)
	u := cache_upload(s, who, id)
	testing.expect(t, u != nil, loc = loc)
	testing.expect(t, cache_piece_begin(s, u, size) == .None && cache_piece_begin(s, u, size / 2) == .None, loc = loc)
	os.write_at(u.file, make([]u8, int(size), context.temp_allocator), 0)
	testing.expect_value(t, cache_piece_done(u, size / 2, size, time.unix(at, 0)), "")
	testing.expect_value(t, cache_piece_done(u, 0, size / 2, time.unix(at, 0)), "")
	n: i64
	n, refusal, err = cache_commit(s, u, at)
	testing.expect(t, n == size && refusal == .None && err == "", err, loc = loc)
	return id
}

@(private = "file")
expect_find :: proc(t: ^testing.T, s: ^Cache_Store, who: Cache_Pass, keys: []string, now: i64, want: i64, loc := #caller_location) {
	e, err := cache_find(s, who, keys, "v", now)
	testing.expect_value(t, err, "", loc = loc)
	testing.expect_value(t, e.id, want, loc = loc)
}

@(private = "file")
files_of :: proc(s: ^Cache_Store, sub: string) -> int {
	list, _ := os.read_all_directory_by_path(fmt.tprintf("%s/%s", s.cfg.data_dir, sub), context.temp_allocator)
	return len(list)
}

@(test)
test_cache_store_sides :: proc(t: ^testing.T) {
	s: Cache_Store
	cfg := Cache_Server_Config{data_dir = temp_dir(t), max_size = 1000, repo_size = 1000, unused_days = 14}
	defer os.remove_all(cfg.data_dir)
	testing.expect_value(t, cache_open(&s, cfg, 0), "")
	defer cache_close(&s)
	main := Cache_Pass{repo = 5}
	pr := Cache_Pass{repo = 5, pr = 7}
	other_pr := Cache_Pass{repo = 5, pr = 8}
	other := Cache_Pass{repo = 6}

	a := save(t, &s, main, "Deps-Linux-1", 10, 100)
	expect_find(t, &s, main, {"deps-linux-1"}, 100, a) // keys have no case
	expect_find(t, &s, pr, {"deps-linux-1"}, 100, a)
	expect_find(t, &s, other, {"deps-linux-1"}, 100, 0)
	e, _ := cache_find(&s, main, {"deps-linux-1"}, "another version", 100)
	testing.expect_value(t, e.id, 0)

	// A pull request's own entry is for itself.
	b := save(t, &s, pr, "deps-linux-1", 20, 110)
	expect_find(t, &s, pr, {"deps-linux-1"}, 110, b)
	expect_find(t, &s, main, {"deps-linux-1"}, 110, a)
	expect_find(t, &s, other_pr, {"deps-linux-1"}, 110, a)
	for c in ([]struct {
		who: Cache_Pass,
		id:  i64,
		ok:  bool,
	}{{main, a, true}, {main, b, false}, {pr, a, true}, {pr, b, true}, {other_pr, b, false}, {other, a, false}, {other, b, false}, {main, 99, false}}) {
		ok, err := cache_may_read(&s, c.who, c.id)
		testing.expectf(t, err == "" && ok == c.ok, "%v reads %d: %v", c.who, c.id, ok)
	}

	// Keys in order; an exact one before one that only starts so, and the newest of those.
	c := save(t, &s, main, "deps-linux-2", 10, 120)
	d := save(t, &s, main, "deps-linux", 10, 90)
	expect_find(t, &s, main, {"deps-linux"}, 130, d)
	expect_find(t, &s, main, {"deps-linux-"}, 130, c)
	expect_find(t, &s, main, {"nothing", "deps-linux-1"}, 130, a)
	expect_find(t, &s, main, {"%", "deps_linux"}, 130, 0) // no patterns

	// The same key again: the new one takes the old one's place.
	a2 := save(t, &s, main, "deps-linux-1", 30, 140)
	expect_find(t, &s, main, {"deps-linux-1"}, 140, a2)
	expect_find(t, &s, pr, {"deps-linux-1"}, 140, b)
	testing.expect_value(t, files_of(&s, "entries"), 4)

	// Uploads of others can't be touched.
	id, _, _ := cache_reserve(&s, pr, "k", "v", 4, time.unix(150, 0))
	testing.expect(t, cache_upload(&s, main, id) == nil && cache_upload(&s, other_pr, id) == nil && cache_upload(&s, other, id) == nil && cache_upload(&s, pr, id) != nil)

	// What no job used for two weeks goes.
	testing.expect_value(t, cache_tidy(&s, 135 + 14 * 86400), "")
	expect_find(t, &s, main, {"deps-linux-1"}, 140, a2)
	expect_find(t, &s, main, {"deps-linux-2"}, 140, 0)
}

@(test)
test_cache_store_room :: proc(t: ^testing.T) {
	s: Cache_Store
	cfg := Cache_Server_Config{data_dir = temp_dir(t), max_size = 100, repo_size = 60, unused_days = 14}
	defer os.remove_all(cfg.data_dir)
	testing.expect_value(t, cache_open(&s, cfg, 0), "")
	defer cache_close(&s)
	main := Cache_Pass{repo = 5}
	pr := Cache_Pass{repo = 5, pr = 7}
	other := Cache_Pass{repo = 6}

	a := save(t, &s, main, "a", 20, 100)
	b := save(t, &s, main, "b", 20, 101)
	p := save(t, &s, pr, "p", 20, 102)
	expect_find(t, &s, main, {"a"}, 103, a) // used: so b is the oldest
	// A pull request that saves a lot pushes out its own entries, not the branches'.
	q := save(t, &s, pr, "q", 20, 104)
	expect_find(t, &s, pr, {"p"}, 104, 0)
	expect_find(t, &s, pr, {"q"}, 104, q)
	c := save(t, &s, main, "c", 30, 105)
	expect_find(t, &s, pr, {"q"}, 105, 0)
	expect_find(t, &s, main, {"b"}, 105, 0)
	expect_find(t, &s, main, {"a"}, 105, a)
	expect_find(t, &s, main, {"c"}, 105, c)
	// All together.
	x := save(t, &s, other, "x", 60, 106)
	expect_find(t, &s, other, {"x"}, 106, x)
	expect_find(t, &s, main, {"a"}, 106, 0)
	expect_find(t, &s, main, {"c"}, 106, c)
	testing.expect_value(t, files_of(&s, "entries"), 2)
	_, _ = b, p

	// Too big: as announced, in a piece, or with the other uploads of the repository.
	at := time.unix(200, 0)
	_, refusal, _ := cache_reserve(&s, main, "big", "v", 61, at)
	testing.expect_value(t, refusal, Cache_Refusal.Too_Big)
	id, _, _ := cache_reserve(&s, main, "big", "v", 0, at)
	u := cache_upload(&s, main, id)
	testing.expect(t, cache_piece_begin(&s, u, 61) == .Too_Big && cache_piece_begin(&s, u, 40) == .None)
	id2, _, _ := cache_reserve(&s, other, "big", "v", 30, at)
	u2 := cache_upload(&s, other, id2)
	testing.expect(t, cache_piece_begin(&s, u2, 21) == .Too_Big && cache_piece_begin(&s, u2, 20) == .None) // before the first is in
	testing.expect(t, cache_piece_begin(&s, u2, 31) == .Too_Big) // more than announced
	// Bad ones.
	for bad in ([][2]string{{"", "v"}, {"k", ""}, {"a,b", "v"}, {strings.repeat("k", 513, context.temp_allocator), "v"}, {"a\x00b", "v"}, {"a\nb", "v"}}) {
		_, refusal, _ = cache_reserve(&s, main, bad[0], bad[1], 1, at)
		testing.expect_value(t, refusal, Cache_Refusal.Bad_Request)
	}
	// Pieces with a gap, and fewer than announced.
	_, refusal, _ = cache_commit(&s, u, 200)
	testing.expect(t, refusal == .Unfinished && cache_upload(&s, main, id) != nil) // the piece still comes in
	cache_piece_done(u, 0, 10, at)
	cache_piece_done(u, 11, 40, at)
	_, refusal, _ = cache_commit(&s, u, 200)
	testing.expect(t, refusal == .Bad_Request && cache_upload(&s, main, id) == nil)
	cache_piece_done(u2, 0, 20, at)
	_, refusal, _ = cache_commit(&s, u2, 200)
	testing.expect_value(t, refusal, Cache_Refusal.Bad_Request)
	testing.expect_value(t, files_of(&s, "uploads"), 0)

	// Not too many at once; those that stand still go.
	for _ in 0 ..< CACHE_REPO_UPLOADS_MAX {
		_, refusal, _ = cache_reserve(&s, main, "n", "v", 0, at)
		testing.expect_value(t, refusal, Cache_Refusal.None)
	}
	_, refusal, _ = cache_reserve(&s, main, "n", "v", 0, at)
	testing.expect_value(t, refusal, Cache_Refusal.Busy)
	for who in ([]Cache_Pass{pr, other}) {
		_, refusal, _ = cache_reserve(&s, who, "n", "v", 0, at)
		testing.expect_value(t, refusal, Cache_Refusal.None)
	}
	_, refusal, _ = cache_reserve(&s, main, "n", "v", 0, time.time_add(at, CACHE_UPLOAD_IDLE + time.Second))
	testing.expect(t, refusal == .None && len(s.uploads) == 1)
}

// What the jobs of pull requests can't take from the branches: their entries, their places, the disk.
@(test)
test_cache_store_pull_requests :: proc(t: ^testing.T) {
	s: Cache_Store
	cfg := Cache_Server_Config{data_dir = temp_dir(t), max_size = 100, repo_size = 60, unused_days = 14}
	defer os.remove_all(cfg.data_dir)
	testing.expect_value(t, cache_open(&s, cfg, 0), "")
	defer cache_close(&s)
	main := Cache_Pass{repo = 5}
	pr := Cache_Pass{repo = 5, pr = 7}
	other := Cache_Pass{repo = 6}
	at := time.unix(100, 0)

	_, refusal, _ := cache_reserve(&s, pr, "q", "v", 31, at) // more than half of repo_size
	testing.expect_value(t, refusal, Cache_Refusal.Too_Big)
	a := save(t, &s, main, "a", 40, 100)
	p := save(t, &s, pr, "p", 10, 101)
	_, refusal, _ = cache_reserve(&s, pr, "q", "v", 22, at) // even without p there is no room
	testing.expect_value(t, refusal, Cache_Refusal.Too_Big)
	id, _, _ := cache_reserve(&s, pr, "q", "v", 0, at) // it did not say how big it is
	u := cache_upload(&s, pr, id)
	testing.expect_value(t, cache_piece_begin(&s, u, 22), Cache_Refusal.None)
	cache_piece_done(u, 0, 22, at)
	_, refusal, _ = cache_commit(&s, u, 102)
	testing.expect(t, refusal == .Too_Big && len(s.uploads) == 0 && files_of(&s, "uploads") == 0)
	expect_find(t, &s, pr, {"p"}, 103, p)
	q := save(t, &s, pr, "q", 20, 104)
	expect_find(t, &s, pr, {"p"}, 104, 0)
	expect_find(t, &s, pr, {"q"}, 104, q)
	expect_find(t, &s, main, {"a"}, 104, a)
	// Nor what the branches of other repositories saved.
	b := save(t, &s, other, "b", 50, 105)
	_, refusal, _ = cache_reserve(&s, {repo = 7, pr = 1}, "x", "v", 12, at)
	testing.expect_value(t, refusal, Cache_Refusal.Too_Big)
	save(t, &s, {repo = 7, pr = 1}, "x", 10, 106)
	expect_find(t, &s, main, {"a"}, 107, a)
	expect_find(t, &s, other, {"b"}, 107, b)

	// The same key again needs no room besides its own.
	c := save(t, &s, main, "c", 10, 108) // 40 + 10 + 50: all is full, and x had to go
	expect_find(t, &s, main, {"a"}, 109, a) // so c would go first
	a = save(t, &s, main, "a", 40, 110)
	expect_find(t, &s, main, {"a"}, 110, a)
	expect_find(t, &s, main, {"c"}, 110, c)
	expect_find(t, &s, other, {"b"}, 110, b)

	// Uploads: all pull requests together get half.
	id, _, _ = cache_reserve(&s, {repo = 8, pr = 1}, "y", "v", 0, at)
	u = cache_upload(&s, {repo = 8, pr = 1}, id)
	testing.expect(t, cache_piece_begin(&s, u, 31) == .Too_Big && cache_piece_begin(&s, u, 30) == .None)
	id2, _, _ := cache_reserve(&s, {repo = 9, pr = 1}, "y", "v", 0, at)
	u2 := cache_upload(&s, {repo = 9, pr = 1}, id2)
	testing.expect_value(t, cache_piece_begin(&s, u2, 1), Cache_Refusal.Too_Big)
	id3, _, _ := cache_reserve(&s, main, "y", "v", 0, at)
	u3 := cache_upload(&s, main, id3)
	testing.expect(t, cache_piece_begin(&s, u3, 31) == .Too_Big && cache_piece_begin(&s, u3, 30) == .None)
	// A piece that breaks off counts with what it wrote.
	cache_piece_failed(u, 5, 30)
	testing.expect(t, cache_piece_begin(&s, u2, 26) == .Too_Big && cache_piece_begin(&s, u2, 25) == .None)

	// And half of the places.
	n := 2
	for r in i64(20) ..< 40 {
		for _ in 0 ..< 4 {
			_, refusal, _ = cache_reserve(&s, {repo = r, pr = 1}, "n", "v", 0, at)
			n += 1 if refusal == .None else 0
		}
	}
	testing.expect_value(t, n, CACHE_UPLOADS_MAX / 2)
	_, refusal, _ = cache_reserve(&s, other, "n", "v", 0, at)
	testing.expect_value(t, refusal, Cache_Refusal.None)
}

@(test)
test_cache_pieces :: proc(t: ^testing.T) {
	s: Cache_Store
	cfg := Cache_Server_Config{data_dir = temp_dir(t), max_size = 1000, repo_size = 1000, unused_days = 14}
	defer os.remove_all(cfg.data_dir)
	testing.expect_value(t, cache_open(&s, cfg, 0), "")
	defer cache_close(&s)
	main := Cache_Pass{repo = 5}
	at := time.unix(100, 0)
	id, _, _ := cache_reserve(&s, main, "k", "v", 0, at)
	u := cache_upload(&s, main, id)
	for step in ([]struct {
		piece: [2]i64,
		want:  [][2]i64,
	} {
		{{20, 30}, {{20, 30}}},
		{{20, 30}, {{20, 30}}}, // once more
		{{50, 60}, {{20, 30}, {50, 60}}},
		{{0, 10}, {{0, 10}, {20, 30}, {50, 60}}},
		{{30, 35}, {{0, 10}, {20, 35}, {50, 60}}},
		{{9, 20}, {{0, 35}, {50, 60}}},
		{{5, 7}, {{0, 35}, {50, 60}}},
		{{70, 80}, {{0, 35}, {50, 60}, {70, 80}}},
		{{34, 71}, {{0, 80}}},
	}) {
		cache_piece_done(u, step.piece[0], step.piece[1], at)
		testing.expectf(t, slice.equal(u.got[:], step.want), "after %v: %v", step.piece, u.got[:])
	}
	for _ in 0 ..< CACHE_UPLOAD_PIECES_MAX {
		testing.expect_value(t, cache_piece_begin(&s, u, 90), Cache_Refusal.None)
	}
	testing.expect_value(t, cache_piece_begin(&s, u, 90), Cache_Refusal.Busy)
	// One that stands still goes with any request, and only whole pieces keep it.
	cache_piece_failed(u, 85, 90)
	testing.expect(t, cache_sweep(&s, time.time_add(at, CACHE_UPLOAD_IDLE)) == "" && len(s.uploads) == 1)
	testing.expect(t, cache_sweep(&s, time.time_add(at, CACHE_UPLOAD_IDLE + time.Second)) == "" && len(s.uploads) == 0)
}

// A restart: entries stay, and what was half done goes.
@(test)
test_cache_store_restart :: proc(t: ^testing.T) {
	cfg := Cache_Server_Config{data_dir = temp_dir(t), max_size = 1000, repo_size = 1000, unused_days = 14}
	defer os.remove_all(cfg.data_dir)
	main := Cache_Pass{repo = 5}
	a, b, c: i64
	{
		s: Cache_Store
		testing.expect_value(t, cache_open(&s, cfg, 100), "")
		a = save(t, &s, main, "a", 10, 100)
		b = save(t, &s, main, "b", 10, 100)
		c = save(t, &s, main, "c", 10, 100)
		os.remove(cache_entry_path(&s, b))
		_ = os.write_entire_file(cache_entry_path(&s, c), []u8{1, 2}) // cut short
		_ = os.write_entire_file(cache_entry_path(&s, 50), []u8{1}) // without a row
		_ = os.write_entire_file(fmt.tprintf("%s/uploads/51", cfg.data_dir), []u8{1})
		cache_close(&s)
	}
	s: Cache_Store
	testing.expect_value(t, cache_open(&s, cfg, 100), "")
	defer cache_close(&s)
	expect_find(t, &s, main, {"a"}, 100, a)
	expect_find(t, &s, main, {"b", "c"}, 100, 0)
	testing.expect(t, files_of(&s, "entries") == 1 && files_of(&s, "uploads") == 0)
	d := save(t, &s, main, "d", 10, 100)
	testing.expect(t, d > 50 && d > 100 * 1000) // no id again, also not of an upload that was never finished
}

// ---- over HTTP ----

@(private = "file")
Test_Server :: struct {
	c:      ^Cache_Server,
	thread: ^thread.Thread,
	ready:  ^sync.Sema,
	base:   string,
}

@(private = "file")
server_start :: proc(t: ^testing.T) -> (s: Test_Server) {
	s.c = new(Cache_Server)
	cfg := Cache_Server_Config{listen = {address = net.IP4_Loopback, port = 0}, key = KEY, data_dir = strings.clone(temp_dir(t)), max_size = 1 << 30, repo_size = 1 << 30, unused_days = 14}
	now := time.time_to_unix(time.now())
	testing.expect_value(t, cache_open(&s.c.store, cfg, now), "")
	cache_server_make(s.c)
	s.ready = new(sync.Sema)
	s.thread = thread.create_and_start_with_poly_data2(s.c, s.ready, proc(c: ^Cache_Server, ready: ^sync.Sema) {
		context.logger = log.nil_logger()
		lerr := http.listen(&c.server)
		assert(lerr == nil)
		sync.sema_post(ready)
		serr := http.serve(&c.server)
		assert(serr == nil)
		http.server_destroy(&c.server)
	})
	sync.sema_wait(s.ready)
	s.base = fmt.aprintf("http://127.0.0.1:%d", s.c.server.endpoint.port)
	return
}

@(private = "file")
server_stop :: proc(s: Test_Server) {
	http.shutdown(&s.c.server)
	thread.join(s.thread)
	thread.destroy(s.thread)
	cache_close(&s.c.store)
	os.remove_all(s.c.store.cfg.data_dir)
}

@(private = "file")
ask :: proc(t: ^testing.T, method, url: string, body: []u8 = nil, headers: ..string, loc := #caller_location) -> (status: int, reply: []u8) {
	resp, err := http_do({method = method, url = url, headers = headers, body = body, timeout = 20, body_max = 64 << 20})
	testing.expect_value(t, err, "", loc = loc)
	return resp.status, resp.body
}

@(test)
test_cache_http :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	http_init()
	s := server_start(t)
	defer server_stop(s)
	soon := time.time_to_unix(time.now()) + 600
	job :: proc(s: Test_Server, who: Cache_Pass) -> string {
		return fmt.tprintf("%s/%s/_apis/artifactcache", s.base, cache_pass_text(who, KEY))
	}
	main := job(s, {repo = 5, expires = soon})
	pr := job(s, {repo = 5, pr = 7, expires = soon})
	other := job(s, {repo = 6, expires = soon})

	status, reply := ask(t, "GET", fmt.tprintf("%s/", s.base))
	testing.expect_value(t, status, 200)
	// http_do takes no more than it was told to.
	testing.expect(t, len(reply) > 1)
	_, herr := http_do({url = fmt.tprintf("%s/", s.base), timeout = 20, body_max = len(reply)})
	testing.expect_value(t, herr, "")
	_, herr = http_do({url = fmt.tprintf("%s/", s.base), timeout = 20, body_max = len(reply) - 1})
	testing.expect(t, strings.contains(herr, "the answer is longer than"), herr)

	// Without a valid pass nothing works.
	for bad in ([]string{"x", cache_pass_text({repo = 5, expires = soon - 9999}, KEY), cache_pass_text({repo = 5, expires = soon}, "another key of at least 32 characters")}) {
		for what in ([][2]string{{"GET", "cache?keys=a&version=v"}, {"POST", "caches"}, {"PATCH", "caches/1"}, {"POST", "caches/1"}, {"GET", "artifacts/1"}}) {
			status, _ = ask(t, what[0], fmt.tprintf("%s/%s/_apis/artifactcache/%s", s.base, bad, what[1]), transmute([]u8)string("{}") if what[0] != "GET" else nil)
			testing.expectf(t, status == 403, "%s %s: %d", what[0], what[1], status)
		}
	}

	FIND :: "cache?keys=node-%C3%9C%201,node-&version=v"
	status, _ = ask(t, "GET", fmt.tprintf("%s/%s", main, FIND))
	testing.expect_value(t, status, 204)

	// 5 MB in pieces: the last one first.
	archive := make([]u8, 5 << 20)
	defer delete(archive)
	for &b, i in archive {
		b = u8(i * 7 + i >> 13)
	}
	Reserved :: struct {
		cacheId: i64,
	}
	put :: proc(t: ^testing.T, job: string, archive: []u8, loc := #caller_location) -> i64 {
		status, reply := ask(t, "POST", fmt.tprintf("%s/caches", job), transmute([]u8)fmt.tprintf(`{{"key":"Node-Ü 1","version":"v","cacheSize":%d}}`, len(archive)), "Content-Type: application/json", loc = loc)
		testing.expect_value(t, status, 200, loc = loc)
		r: Reserved
		json.unmarshal(reply, &r, allocator = context.temp_allocator)
		half := len(archive) / 2
		for piece in ([][2]int{{half, len(archive)}, {0, half}}) {
			status, _ = ask(t, "PATCH", fmt.tprintf("%s/caches/%d", job, r.cacheId), archive[piece[0]:piece[1]], fmt.tprintf("Content-Range: bytes %d-%d/*", piece[0], piece[1] - 1), "Transfer-Encoding: chunked" if piece[0] == 0 else "X-A: b", loc = loc)
			testing.expect_value(t, status, 200, loc = loc)
		}
		return r.cacheId
	}
	id := put(t, main, archive)
	status, _ = ask(t, "GET", fmt.tprintf("%s/%s", main, FIND))
	testing.expect_value(t, status, 204) // not yet
	for who in ([]string{pr, other}) {
		status, _ = ask(t, "POST", fmt.tprintf("%s/caches/%d", who, id), transmute([]u8)string("{}"))
		testing.expect_value(t, status, 404)
	}
	status, _ = ask(t, "POST", fmt.tprintf("%s/caches/%d", main, id), transmute([]u8)fmt.tprintf(`{{"size":%d}}`, len(archive)), "Content-Type: application/json")
	testing.expect_value(t, status, 200)

	Found :: struct {
		result, archiveLocation, cacheKey: string,
	}
	for who in ([]string{main, pr}) {
		status, reply = ask(t, "GET", fmt.tprintf("%s/%s", who, FIND))
		testing.expect_value(t, status, 200)
		f: Found
		json.unmarshal(reply, &f, allocator = context.temp_allocator)
		testing.expect(t, f.result == "hit" && f.cacheKey == "node-ü 1" && strings.has_prefix(f.archiveLocation, who), f.archiveLocation)
		status, reply = ask(t, "GET", f.archiveLocation)
		testing.expect(t, status == 200 && string(reply) == string(archive), "the archive differs")
		status, reply = ask(t, "GET", f.archiveLocation, nil, "Range: bytes=100-199")
		testing.expect(t, status == 206 && string(reply) == string(archive[100:200]), "the part differs")
	}
	status, _ = ask(t, "GET", fmt.tprintf("%s/%s", other, FIND))
	testing.expect_value(t, status, 204)
	status, _ = ask(t, "GET", fmt.tprintf("%s/artifacts/%d", other, id))
	testing.expect_value(t, status, 404)

	// Bad pieces.
	id = put(t, pr, archive[:1000])
	junk := make([]u8, 100, context.temp_allocator)
	for bad in ([]struct {
		range: string,
		want:  int,
	}{{"bytes 0-1000/*", 413}, {"bytes 0-4/*", 400}, {"bytes 0-98/*", 400}, {"bytes 5-4/*", 400}, {"0-99", 400}, {"bytes -1-99/*", 400}}) {
		status, _ = ask(t, "PATCH", fmt.tprintf("%s/caches/%d", pr, id), junk, fmt.tprintf("Content-Range: %s", bad.range))
		testing.expectf(t, status == bad.want, "%s: %d", bad.range, status)
	}
	// Less than it said.
	status, _ = ask(t, "PATCH", fmt.tprintf("%s/caches/%d", pr, id), archive[200:300], "Content-Range: bytes 200-999/*")
	testing.expect_value(t, status, 400)
	// A piece that breaks off leaves nothing behind that blocks the commit, or the space of others.
	{
		socket, derr := net.dial_tcp(net.Endpoint{net.IP4_Loopback, s.c.server.endpoint.port})
		testing.expect(t, derr == nil)
		path := fmt.tprintf("%s/caches/%d", pr, id)[len(s.base):]
		net.send_tcp(socket, transmute([]u8)fmt.tprintf("PATCH %s HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Range: bytes 900-999/*\r\nContent-Length: 100\r\n\r\n", path))
		line: [64]u8
		n, _ := net.recv_tcp(socket, line[:]) // the server has begun with the piece
		testing.expect(t, strings.has_prefix(string(line[:n]), "HTTP/1.1 100"), string(line[:n]))
		net.send_tcp(socket, archive[900:903])
		commit := fmt.tprintf("%s/caches/%d", pr, id)
		// Another one with the same bytes does not end it.
		status, _ = ask(t, "PATCH", commit, archive[900:1000], "Content-Range: bytes 900-999/*")
		testing.expect_value(t, status, 200)
		status, _ = ask(t, "POST", commit, transmute([]u8)string("{}"))
		testing.expect_value(t, status, 409)
		net.close(socket)
		for since := time.now(); status == 409 && time.since(since) < 15 * time.Second; {
			status, _ = ask(t, "POST", commit, transmute([]u8)string("{}"))
		}
		testing.expect_value(t, status, 200)
		status, reply = ask(t, "GET", fmt.tprintf("%s/artifacts/%d", pr, id))
		testing.expect(t, status == 200 && string(reply) == string(archive[:1000]), "a bad piece was written")
	}
	// Only a PATCH may be big, whether it says so or not.
	for header in ([]string{"X-A: b", "Transfer-Encoding: chunked"}) {
		status, _ = ask(t, "POST", fmt.tprintf("%s/caches", pr), archive[:CACHE_JSON_MAX + 1], header)
		testing.expect_value(t, status, 413)
	}
	// 20 keys are too many.
	status, _ = ask(t, "GET", fmt.tprintf("%s/cache?keys=%s&version=v", pr, strings.repeat("a,", 20, context.temp_allocator)))
	testing.expect_value(t, status, 400)
}
