package orcjo

// The job cache: what actions/cache keeps between jobs, for job machines that live for one job.
//
// `orcjo --cache-server` is a process of its own, on a machine with disk space (cache_server.odin
// has its HTTP side). OrcJo gives each job an address with a pass in it: who the job is, signed with
// a key that only OrcJo and the cache server have. So a job can't act for another repository, and
// the cache server needs to ask no one. See docs/cache.md.

import "core:crypto/hash"
import "core:crypto/hmac"
import "core:encoding/hex"
import "core:encoding/ini"
import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

CACHE_KEY_MIN :: 32 // characters
CACHE_GB :: 1_000_000_000
CACHE_UPLOADS_MAX :: 64 // at once; pull requests get half of them
CACHE_REPO_UPLOADS_MAX :: 16 // at once, of one repository's branches, and as many of its pull requests
CACHE_UPLOAD_IDLE :: 10 * time.Minute // an upload that got no whole piece for this long is given up
CACHE_UPLOAD_PIECES_MAX :: 8 // of one upload that come in at once; actions/cache sends 4
CACHE_UPLOAD_PARTS_MAX :: 10_000 // of one upload that don't touch each other
CACHE_TEXT_MAX :: 512 // characters of a key or version, as with GitHub
CACHE_KEYS_MAX :: 10 // of one lookup, as with GitHub
CACHE_PASS_SLACK :: 10 * time.Minute // a pass outlives its machine's max_lifetime by this

// ---- who a job is ----

// Cache_Pass: what a job may do. It reads what its repository's branches and tags saved, and for a
// pull request first what that pull request saved. It writes only to its own side.
Cache_Pass :: struct {
	repo:    i64, // Forgejo's id
	pr:      i64, // the pull request's number, or 0
	expires: i64, // unix time
}

@(private = "file")
cache_mac :: proc(signed, key: string) -> string {
	tag: [32]u8
	// The text says what the signature is for, should the key ever serve something else too.
	hmac.sum(hash.Algorithm.SHA256, tag[:], transmute([]u8)strings.concatenate({"orcjo cache pass\n", signed}, context.temp_allocator), transmute([]u8)key)
	return string(hex.encode(tag[:], context.temp_allocator))
}

// cache_pass_text signs a pass: 1-<expires>-<repo>-<pr>-<signature>. It fits in a URL's path.
cache_pass_text :: proc(p: Cache_Pass, key: string) -> string {
	signed := fmt.tprintf("1-%d-%d-%d", p.expires, p.repo, p.pr)
	return fmt.tprintf("%s-%s", signed, cache_mac(signed, key))
}

cache_pass_read :: proc(text, key: string, now: i64) -> (p: Cache_Pass, ok: bool) {
	cut := strings.last_index_byte(text, '-')
	if cut < 0 || len(text) > 200 {
		return
	}
	signed := text[:cut]
	tag, herr := hex.decode(transmute([]u8)text[cut + 1:], context.temp_allocator)
	if herr != nil || !hmac.verify(hash.Algorithm.SHA256, tag, transmute([]u8)strings.concatenate({"orcjo cache pass\n", signed}, context.temp_allocator), transmute([]u8)key) {
		return
	}
	parts := strings.split(signed, "-", context.temp_allocator)
	if len(parts) != 4 || parts[0] != "1" {
		return
	}
	p.expires = strconv.parse_i64(parts[1], 10) or_return
	p.repo = strconv.parse_i64(parts[2], 10) or_return
	p.pr = strconv.parse_i64(parts[3], 10) or_return
	return p, p.repo > 0 && p.pr >= 0 && now < p.expires
}

// cache_pr says which side of the cache a run belongs to: that of a pull request, whose code no one
// may have looked at yet, or (0) that of the repository. ok is false if it can't tell. A run for a
// pull request that has the base branch's workflow (pull_request_target) also stays on the pull
// request's side: such workflows often build its code.
cache_pr :: proc(run: Fj_Run) -> (pr: i64, ok: bool) {
	if strings.has_prefix(run.trigger_event, "pull_request") {
		if !strings.has_prefix(run.prettyref, "#") {
			return
		}
		pr, ok = strconv.parse_i64(run.prettyref[1:], 10)
		return pr, ok && pr > 0
	}
	// A branch may be called "#5" too. That is not pull request 5, and better safe than sorry.
	return 0, run.trigger_event != "" && !run.is_fork_pull_request && !strings.has_prefix(run.prettyref, "#")
}

// ---- configuration ----

// Cache_Config: the [cache] section of orcjo.ini. Without it jobs get no cache.
Cache_Config :: struct {
	url: string, // of the cache server, as the job machines reach it; no slash at the end
	key: string, // shared with the cache server
}

// Cache_Server_Config: the [cache-server] section, in a file of the cache server's own.
Cache_Server_Config :: struct {
	listen:      net.Endpoint,
	data_dir:    string,
	key:         string,
	max_size:    i64, // bytes
	repo_size:   i64, // bytes, of one repository
	unused_days: int,
}

@(private = "file")
cache_key :: proc(m: ini.Map, section: string, getenv: proc(key: string) -> string) -> (key, err: string) {
	if key, err = ini_secret(m, section, "key", getenv); err != "" {
		return
	}
	if len(key) < CACHE_KEY_MIN {
		return "", fmt.tprintf("config: [%s] the key must have at least %d characters, such as from: openssl rand -hex 32", section, CACHE_KEY_MIN)
	}
	return strings.clone(key), ""
}

cache_config :: proc(m: ini.Map, getenv: proc(key: string) -> string) -> (cfg: Cache_Config, err: string) {
	if "cache" not_in m {
		return
	}
	cfg.url = strings.clone(strings.trim_right(ini_get(m, "cache", "url"), "/"))
	if !cache_url_valid(cfg.url) {
		return {}, "config: [cache] url must be http://ADDRESS:PORT or https://ADDRESS, without a user, a ? or a #"
	}
	cfg.key, err = cache_key(m, "cache", getenv)
	return
}

// cache_url_valid: the address goes into the runner's configuration on the job machines, so it may
// only have what the bootstraps let through.
cache_url_valid :: proc(url: string) -> bool {
	rest := strings.trim_prefix(strings.trim_prefix(url, "https://"), "http://")
	if rest == url || rest == "" {
		return false
	}
	for c in rest {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '.', ':', '/', '-', '_', '[', ']':
		case:
			return false
		}
	}
	return true
}

cache_server_config :: proc(src: string, getenv: proc(key: string) -> string) -> (cfg: Cache_Server_Config, err: string) {
	S :: "cache-server"
	m, aerr := ini.load_map_from_string(src, context.allocator)
	if aerr != nil {
		return {}, "config: out of memory"
	}
	if S not_in m {
		return {}, "config: no [cache-server] section"
	}
	ok: bool
	listen := ini_get(m, S, "listen")
	if cfg.listen, ok = net.parse_endpoint(listen); !ok || cfg.listen.port == 0 {
		return {}, fmt.tprintf("config: [cache-server] listen: expected ADDRESS:PORT, got %q", listen)
	}
	cfg.data_dir = strings.clone(ini_get(m, S, "data_dir", getenv("STATE_DIRECTORY")))
	if cfg.data_dir == "" {
		return {}, "config: [cache-server] data_dir is required (systemd's StateDirectory= also sets it)"
	}
	if cfg.key, err = cache_key(m, S, getenv); err != "" {
		return
	}
	gb: int
	if gb, err = ini_get_int(m, S, "max_size", 0); err != "" {
		return
	}
	if gb < 1 {
		return {}, "config: [cache-server] max_size is required: the most it may keep, in GB"
	}
	cfg.max_size = i64(gb) * CACHE_GB
	if gb, err = ini_get_int(m, S, "repo_size", max(gb / 4, 1)); err != "" {
		return
	}
	if gb < 1 || i64(gb) * CACHE_GB > cfg.max_size {
		return {}, "config: [cache-server] repo_size must be at least 1 and at most max_size"
	}
	cfg.repo_size = i64(gb) * CACHE_GB
	if cfg.unused_days, err = ini_get_int(m, S, "unused_days", 14); err != "" {
		return
	}
	if cfg.unused_days < 1 {
		return {}, "config: [cache-server] unused_days must be at least 1"
	}
	return
}

// ---- the store ----
//
// DIR/entries/ID are the archives, DIR/cache.db says what they are, and DIR/uploads/ID are those that
// still come in. Uploads are only in memory: after a restart their jobs go on without saving. It is
// used by one thread.

Cache_Store :: struct {
	cfg:      Cache_Server_Config,
	db:       Db,
	uploads:  map[i64]^Cache_Upload,
	next_id:  i64,
	tidied:   i64, // unix time
}

Cache_Upload :: struct {
	id:      i64,
	who:     Cache_Pass,
	key:     string, // heap
	version: string, // heap
	size:    i64, // as announced; 0 if it was not
	file:    ^os.File,
	got:     [dynamic][2]i64, // what is in: start, end (exclusive); in order, with gaps between them
	coming:  [dynamic]i64, // the pieces that come in now: where they end
	reach:   i64, // where the furthest byte is that was written, also of pieces that failed
	last:    time.Time, // when the last whole piece came
}

@(private = "file")
cache_schema := [?]cstring {
	`CREATE TABLE entries (
		id      INTEGER PRIMARY KEY,
		repo    INTEGER NOT NULL,
		pr      INTEGER NOT NULL, -- 0 for the repository's own
		key     TEXT NOT NULL, -- in lower case
		version TEXT NOT NULL, -- a hash of the paths and the compression
		size    INTEGER NOT NULL,
		created INTEGER NOT NULL,
		used    INTEGER NOT NULL
	) STRICT;
	CREATE INDEX entries_repo ON entries(repo, pr, version);`,
}

cache_entry_path :: proc(s: ^Cache_Store, id: i64) -> string {
	return fmt.tprintf("%s/entries/%d", s.cfg.data_dir, id)
}

@(private = "file")
cache_upload_path :: proc(s: ^Cache_Store, id: i64) -> string {
	return fmt.tprintf("%s/uploads/%d", s.cfg.data_dir, id)
}

// cache_open opens the store, or makes it, and removes what an earlier end left half done.
cache_open :: proc(s: ^Cache_Store, cfg: Cache_Server_Config, now: i64) -> (err: string) {
	s.cfg = cfg
	for sub in ([2]string{"entries", "uploads"}) {
		dir := fmt.tprintf("%s/%s", cfg.data_dir, sub)
		if sub == "uploads" {
			os.remove_all(dir)
		}
		if derr := os.make_directory_all(dir, {.Read_User, .Write_User, .Execute_User}); derr != nil && !os.is_dir(dir) {
			return fmt.tprintf("cannot make %s: %v", dir, derr)
		}
	}
	if s.db, err = db_open(fmt.tprintf("%s/cache.db", cfg.data_dir), cache_schema[:]); err != "" {
		return
	}
	defer if err != "" {
		db_close(&s.db)
	}

	// Files without a row, and rows without their whole file.
	files := make(map[i64]i64, context.temp_allocator) // id -> size
	list, lerr := os.read_all_directory_by_path(fmt.tprintf("%s/entries", cfg.data_dir), context.temp_allocator)
	if lerr != nil {
		return fmt.tprintf("cannot list %s/entries: %v", cfg.data_dir, lerr)
	}
	for f in list {
		if id, ok := strconv.parse_i64(f.name, 10); ok {
			files[id] = f.size
		}
	}
	entries: []Cache_Row
	if entries, err = cache_rows(s, "SELECT id, size FROM entries"); err != "" {
		return
	}
	for e in entries {
		s.next_id = max(s.next_id, e.id)
		if size, found := files[e.id]; found && size == e.size {
			delete_key(&files, e.id)
		} else if err = cache_remove(s, e.id); err != "" {
			return
		}
	}
	for id in files {
		s.next_id = max(s.next_id, id)
		os.remove(cache_entry_path(s, id))
	}
	// Jobs from before may still name their uploads, which are gone. No new one gets such an id.
	s.next_id = max(s.next_id, now * 1000)
	s.uploads = make(map[i64]^Cache_Upload)
	return cache_tidy(s, now)
}

cache_close :: proc(s: ^Cache_Store) {
	for len(s.uploads) > 0 {
		for _, u in s.uploads {
			cache_upload_drop(s, u)
			break
		}
	}
	delete(s.uploads)
	db_close(&s.db)
}

@(private = "file")
Cache_Row :: struct {
	id, size: i64,
}

// cache_rows reads the entries of a query for id and size.
@(private = "file")
cache_rows :: proc(s: ^Cache_Store, query: cstring, args: ..Db_Value) -> (out: []Cache_Row, err: string) {
	list := make([dynamic]Cache_Row, 0, 32, context.temp_allocator)
	rows: Db_Rows
	if rows, err = db_query(s.db, query, ..args); err != "" {
		return
	}
	defer db_done(&rows)
	for {
		found: bool
		if found, err = db_next(&rows); !found {
			return list[:], err
		}
		append(&list, Cache_Row{db_col_int(rows, 0), db_col_int(rows, 1)})
	}
}

@(private = "file")
cache_remove :: proc(s: ^Cache_Store, id: i64) -> (err: string) {
	// The row first: a file without one is removed at the next start. A download that has the file
	// open goes on.
	if _, err = db_run(s.db, "DELETE FROM entries WHERE id = ?", id); err == "" {
		os.remove(cache_entry_path(s, id))
	}
	return
}

// cache_tidy removes what no job has used for a while.
cache_tidy :: proc(s: ^Cache_Store, now: i64) -> (err: string) {
	s.tidied = now
	return cache_remove_all(s, "SELECT id, size FROM entries WHERE used < ?", now - i64(s.cfg.unused_days) * 86400)
}

@(private = "file")
cache_remove_all :: proc(s: ^Cache_Store, query: cstring, args: ..Db_Value) -> (err: string) {
	entries: []Cache_Row
	if entries, err = cache_rows(s, query, ..args); err != "" {
		return
	}
	for e in entries {
		if err = cache_remove(s, e.id); err != "" {
			return
		}
	}
	return
}

// cache_fits: whether there is, or can be made, room for an entry. What a pull request saves takes
// only room that the branches leave, so that it can't push out what they use.
@(private = "file")
cache_fits :: proc(s: ^Cache_Store, who: Cache_Pass, size: i64) -> (ok: bool, err: string) {
	// cache_piece_begin lets no more of it come in.
	if size > (s.cfg.repo_size if who.pr == 0 else s.cfg.repo_size / 2) {
		return false, ""
	}
	if who.pr == 0 {
		return true, ""
	}
	of_repo, all: i64
	if of_repo, err = db_int(s.db, "SELECT coalesce(sum(size), 0) FROM entries WHERE pr = 0 AND repo = ?", who.repo); err != "" {
		return
	}
	if all, err = db_int(s.db, "SELECT coalesce(sum(size), 0) FROM entries WHERE pr = 0"); err != "" {
		return
	}
	return of_repo + size <= s.cfg.repo_size && all + size <= s.cfg.max_size, ""
}

// cache_shrink removes entries until an upload has room (cache_fits has said that it can): those of
// its repository, or of all. What pull requests saved goes first, then what was not used for the
// longest time. The entry that the upload replaces is left out: it goes anyway.
@(private = "file")
cache_shrink :: proc(s: ^Cache_Store, u: ^Cache_Upload, size: i64, all: bool) -> (err: string) {
	entries: []Cache_Row
	if entries, err = cache_rows(s, `SELECT id, size FROM entries
		WHERE (?1 OR repo = ?2) AND NOT (repo = ?2 AND pr = ?3 AND key = ?4 AND version = ?5)
		ORDER BY pr = 0, used, id`, i64(all), u.who.repo, u.who.pr, u.key, u.version); err != "" {
		return
	}
	used := size
	for e in entries {
		used += e.size
	}
	for e in entries {
		if used <= (s.cfg.max_size if all else s.cfg.repo_size) {
			break
		}
		if err = cache_remove(s, e.id); err != "" {
			return
		}
		used -= e.size
	}
	return
}

Cache_Entry :: struct {
	id:   i64, // 0: there is none
	key:  string,
	size: i64,
}

// cache_find looks for what a job asks for: the first of its keys that an entry has, or that an
// entry's key starts with, the newest of those. A pull request's own entries come before the
// repository's.
cache_find :: proc(s: ^Cache_Store, who: Cache_Pass, keys: []string, version: string, now: i64) -> (e: Cache_Entry, err: string) {
	sides := [2]i64{who.pr, 0}
	for pr in sides[0 if who.pr != 0 else 1:] {
		for key in keys {
			rows: Db_Rows
			if rows, err = db_query(s.db, `SELECT id, key, size FROM entries
				WHERE repo = ?1 AND pr = ?2 AND version = ?3 AND substr(key, 1, length(?4)) = ?4
				ORDER BY key = ?4 DESC, created DESC, id DESC LIMIT 1`, who.repo, pr, version, strings.to_lower(key, context.temp_allocator)); err != "" {
				return
			}
			found: bool
			found, err = db_next(&rows)
			if found {
				e = {db_col_int(rows, 0), db_col_text(rows, 1), db_col_int(rows, 2)}
			}
			db_done(&rows)
			if found {
				_, err = db_run(s.db, "UPDATE entries SET used = ? WHERE id = ?", now, e.id)
			}
			if found || err != "" {
				return
			}
		}
	}
	return
}

// cache_may_read: whether the entry is there for this job.
cache_may_read :: proc(s: ^Cache_Store, who: Cache_Pass, id: i64) -> (ok: bool, err: string) {
	n: i64
	n, err = db_int(s.db, "SELECT count(*) FROM entries WHERE id = ? AND repo = ? AND pr IN (0, ?)", id, who.repo, who.pr)
	return n == 1, err
}

// Cache_Refusal: why a job can't save. There may be room or a free place later (Too_Big, Busy), and
// Failed is in the log.
Cache_Refusal :: enum {
	None,
	Bad_Request,
	Not_Found,
	Too_Big,
	Busy,
	Unfinished, // pieces still come in
	Failed,
}

// cache_text_ok: a key or version that can be stored.
cache_text_ok :: proc(text: string) -> bool {
	for c in transmute([]u8)text {
		if c < ' ' || c == 0x7f {
			return false
		}
	}
	return text != "" && len(text) <= CACHE_TEXT_MAX
}

// cache_sweep gives up uploads that stand still, and removes what no job has used for a while.
cache_sweep :: proc(s: ^Cache_Store, now: time.Time) -> (err: string) {
	idle := make([dynamic]^Cache_Upload, 0, 4, context.temp_allocator)
	for _, u in s.uploads {
		if time.diff(u.last, now) > CACHE_UPLOAD_IDLE {
			append(&idle, u)
		}
	}
	for u in idle {
		cache_upload_drop(s, u)
	}
	if time.time_to_unix(now) - s.tidied >= 3600 {
		err = cache_tidy(s, time.time_to_unix(now))
	}
	return
}

// cache_reserve starts an upload. size is what the job says the archive has, or 0.
cache_reserve :: proc(s: ^Cache_Store, who: Cache_Pass, key, version: string, size: i64, now: time.Time) -> (id: i64, refusal: Cache_Refusal, err: string) {
	if !cache_text_ok(key) || strings.contains(key, ",") || !cache_text_ok(version) || size < 0 {
		return 0, .Bad_Request, ""
	}
	if err = cache_sweep(s, now); err != "" {
		return 0, .Failed, err
	}
	fits: bool
	if fits, err = cache_fits(s, who, size); err != "" {
		return 0, .Failed, err
	}
	if !fits {
		return 0, .Too_Big, ""
	}
	of_side, of_prs := 0, 0
	for _, u in s.uploads {
		of_side += 1 if cache_same_side(u.who, who) else 0
		of_prs += 1 if u.who.pr != 0 else 0
	}
	if len(s.uploads) >= CACHE_UPLOADS_MAX || of_side >= CACHE_REPO_UPLOADS_MAX || (who.pr != 0 && of_prs >= CACHE_UPLOADS_MAX / 2) {
		return 0, .Busy, ""
	}
	u := new(Cache_Upload)
	s.next_id += 1
	u^ = {id = s.next_id, who = who, key = strings.to_lower(key), version = strings.clone(version), size = size, last = now}
	oerr: os.Error
	if u.file, oerr = os.open(cache_upload_path(s, u.id), {.Read, .Write, .Create, .Trunc}, {.Read_User, .Write_User}); oerr != nil {
		err = fmt.tprintf("cannot make %s: %v", cache_upload_path(s, u.id), oerr)
		cache_upload_free(u)
		return 0, .Failed, err
	}
	s.uploads[u.id] = u
	return u.id, .None, ""
}

// cache_same_side: both of the repository's branches, or both of its pull requests.
@(private = "file")
cache_same_side :: proc(a, b: Cache_Pass) -> bool {
	return a.repo == b.repo && (a.pr == 0) == (b.pr == 0)
}

// cache_upload finds an upload of this job's side of the cache.
cache_upload :: proc(s: ^Cache_Store, who: Cache_Pass, id: i64) -> ^Cache_Upload {
	if u, found := s.uploads[id]; found && u.who.repo == who.repo && u.who.pr == who.pr {
		return u
	}
	return nil
}

@(private = "file")
cache_upload_free :: proc(u: ^Cache_Upload) {
	if u.file != nil {
		os.close(u.file)
	}
	delete(u.key)
	delete(u.version)
	delete(u.got)
	delete(u.coming)
	free(u)
}

cache_upload_drop :: proc(s: ^Cache_Store, u: ^Cache_Upload) {
	os.remove(cache_upload_path(s, u.id))
	delete_key(&s.uploads, u.id)
	cache_upload_free(u)
}

// cache_piece_begin lets a piece that ends at `end` come in, or says why it may not. All uploads
// together stay below repo_size, and those of pull requests below half of it, so that they can't
// fill the disk. After it comes cache_piece_done or cache_piece_failed.
cache_piece_begin :: proc(s: ^Cache_Store, u: ^Cache_Upload, end: i64) -> Cache_Refusal {
	if u.size > 0 && end > u.size {
		return .Too_Big
	}
	if len(u.coming) >= CACHE_UPLOAD_PIECES_MAX || len(u.got) >= CACHE_UPLOAD_PARTS_MAX {
		return .Busy
	}
	before := cache_upload_takes(u)
	all := max(end, before) - before
	of_prs := all
	for _, other in s.uploads {
		takes := cache_upload_takes(other)
		all += takes
		of_prs += takes if other.who.pr != 0 else 0
	}
	if all > s.cfg.repo_size || (u.who.pr != 0 && of_prs > s.cfg.repo_size / 2) {
		return .Too_Big
	}
	append(&u.coming, end)
	return .None
}

// cache_upload_takes: the space on the disk that an upload has, or will have with what comes in now.
@(private = "file")
cache_upload_takes :: proc(u: ^Cache_Upload) -> (bytes: i64) {
	bytes = u.reach
	for end in u.coming {
		bytes = max(bytes, end)
	}
	return
}

// cache_piece_failed: a piece that should have come up to `end` stopped at `at`.
cache_piece_failed :: proc(u: ^Cache_Upload, at, end: i64) {
	u.reach = max(u.reach, at)
	if i, found := slice.linear_search(u.coming[:], end); found {
		unordered_remove(&u.coming, i)
	}
}

// cache_upload_whole: the size of the archive if its pieces cover it from the start without a gap.
@(private = "file")
cache_upload_whole :: proc(u: ^Cache_Upload) -> (size: i64, ok: bool) {
	if len(u.got) != 1 || u.got[0][0] != 0 {
		return 0, false
	}
	size = u.got[0][1]
	return size, u.size == 0 || u.size == size
}

// cache_commit ends an upload: its archive becomes an entry, in place of the one with the same key.
// The upload is gone afterwards, unless it is Unfinished. With a size and an err, it is saved but
// something else went wrong.
cache_commit :: proc(s: ^Cache_Store, u: ^Cache_Upload, now: i64) -> (size: i64, refusal: Cache_Refusal, err: string) {
	if len(u.coming) > 0 {
		return 0, .Unfinished, ""
	}
	defer cache_upload_drop(s, u) // after a rename only the memory
	whole: bool
	if size, whole = cache_upload_whole(u); !whole {
		return 0, .Bad_Request, ""
	}
	// What was written is on the disk by now for the most part (cache_piece_done).
	if serr := os.sync(u.file); serr != nil {
		return 0, .Failed, fmt.tprintf("writing %s: %v", cache_upload_path(s, u.id), serr)
	}
	fits: bool
	if fits, err = cache_fits(s, u.who, size); err != "" {
		return 0, .Failed, err
	}
	if !fits {
		return size, .Too_Big, ""
	}
	if err = cache_shrink(s, u, size, all = false); err == "" {
		err = cache_shrink(s, u, size, all = true)
	}
	if err != "" {
		return 0, .Failed, err
	}
	if rerr := os.rename(cache_upload_path(s, u.id), cache_entry_path(s, u.id)); rerr != nil {
		return 0, .Failed, fmt.tprintf("moving %s: %v", cache_upload_path(s, u.id), rerr)
	}
	if _, err = db_run(s.db, "INSERT INTO entries (id, repo, pr, key, version, size, created, used) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?7)", u.id, u.who.repo, u.who.pr, u.key, u.version, size, now); err != "" {
		os.remove(cache_entry_path(s, u.id))
		return 0, .Failed, err
	}
	err = cache_remove_all(s, "SELECT id, size FROM entries WHERE repo = ? AND pr = ? AND key = ? AND version = ? AND id <> ?", u.who.repo, u.who.pr, u.key, u.version, u.id)
	return size, .None, err
}

// cache_piece_done notes that bytes start..<end of an upload are in. They go to the disk now, so
// that the commit has little left to wait for.
cache_piece_done :: proc(u: ^Cache_Upload, start, end: i64, now: time.Time) -> (err: string) {
	cache_piece_failed(u, end, end) // it doesn't come in any more
	if serr := os.sync(u.file); serr != nil {
		return fmt.tprintf("writing an upload: %v", serr)
	}
	u.last = now
	// With the parts that it touches it becomes one.
	from, to := start, end
	i := 0
	for i < len(u.got) && u.got[i][1] < start {
		i += 1
	}
	j := i
	for ; j < len(u.got) && u.got[j][0] <= end; j += 1 {
		from, to = min(from, u.got[j][0]), max(to, u.got[j][1])
	}
	remove_range(&u.got, i, j)
	inject_at(&u.got, i, [2]i64{from, to})
	return ""
}

// cache_content_range reads "bytes START-END/*", with END inclusive.
cache_content_range :: proc(text: string) -> (start, end: i64, ok: bool) {
	if !strings.has_prefix(text, "bytes ") {
		return
	}
	range, _, _ := strings.partition(text[len("bytes "):], "/")
	from, dash, to := strings.partition(range, "-")
	if dash == "" {
		return
	}
	start = strconv.parse_i64(from, 10) or_return
	end = strconv.parse_i64(to, 10) or_return
	return start, end, start >= 0 && end >= start && end < max(i64) / 2
}
