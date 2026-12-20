package orcjo

// The web interface's database: SQLite, through the few C functions used here. It holds the users,
// their sessions and the history of jobs. It is never asked for the state of jobs or machines,
// which lives in the machines' tags: losing the database must not disturb a running job.

import "core:c"
import "core:fmt"
import "core:os"
import "core:strings"

foreign import sqlite "system:sqlite3"

@(private = "file")
Sqlite :: distinct rawptr
@(private = "file")
Sqlite_Stmt :: distinct rawptr

@(private = "file", default_calling_convention = "c")
foreign sqlite {
	sqlite3_open_v2 :: proc(path: cstring, db: ^Sqlite, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_close_v2 :: proc(db: Sqlite) -> c.int ---
	sqlite3_busy_timeout :: proc(db: Sqlite, ms: c.int) -> c.int ---
	sqlite3_errmsg :: proc(db: Sqlite) -> cstring ---
	sqlite3_exec :: proc(db: Sqlite, sql: cstring, callback, arg: rawptr, errmsg: ^cstring) -> c.int ---
	sqlite3_changes :: proc(db: Sqlite) -> c.int ---
	sqlite3_prepare_v2 :: proc(db: Sqlite, sql: cstring, size: c.int, stmt: ^Sqlite_Stmt, tail: ^cstring) -> c.int ---
	sqlite3_bind_int64 :: proc(stmt: Sqlite_Stmt, index: c.int, v: i64) -> c.int ---
	sqlite3_bind_text :: proc(stmt: Sqlite_Stmt, index: c.int, v: cstring, size: c.int, destructor: uintptr) -> c.int ---
	sqlite3_step :: proc(stmt: Sqlite_Stmt) -> c.int ---
	sqlite3_finalize :: proc(stmt: Sqlite_Stmt) -> c.int ---
	sqlite3_column_int64 :: proc(stmt: Sqlite_Stmt, col: c.int) -> i64 ---
	sqlite3_column_text :: proc(stmt: Sqlite_Stmt, col: c.int) -> [^]u8 ---
	sqlite3_column_bytes :: proc(stmt: Sqlite_Stmt, col: c.int) -> c.int ---
}

@(private = "file")
OK :: 0
@(private = "file")
ROW :: 100
@(private = "file")
DONE :: 101
@(private = "file")
OPEN_READWRITE_CREATE :: 0x2 | 0x4
@(private = "file")
TRANSIENT :: ~uintptr(0) // SQLite copies the bound value

Db :: struct {
	handle: Sqlite,
}

Db_Value :: union {
	i64,
	string,
}

// Schema changes, in order. PRAGMA user_version counts the ones a database already has, so only
// ever append to this list.
@(private = "file")
migrations := [?]cstring {
	`CREATE TABLE users (
		id       INTEGER PRIMARY KEY,
		name     TEXT NOT NULL UNIQUE COLLATE NOCASE,
		password TEXT NOT NULL,
		created  INTEGER NOT NULL
	) STRICT;
	CREATE TABLE sessions (
		token_hash TEXT PRIMARY KEY,
		user_id    INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
		created    INTEGER NOT NULL,
		last_seen  INTEGER NOT NULL
	) STRICT, WITHOUT ROWID;
	CREATE INDEX sessions_user ON sessions(user_id);`,
	// The history (history.odin). Times are unix times, 0 for not (yet).
	`CREATE TABLE jobs (
		id         INTEGER PRIMARY KEY,
		handle     TEXT NOT NULL UNIQUE,
		job_id     INTEGER NOT NULL, -- Forgejo's
		repo_id    INTEGER NOT NULL,
		name       TEXT NOT NULL DEFAULT '',
		url        TEXT NOT NULL DEFAULT '',
		labels     TEXT NOT NULL DEFAULT '', -- runs-on, with spaces between
		pool       TEXT NOT NULL,
		provider   TEXT NOT NULL,
		machine    TEXT NOT NULL DEFAULT '',
		node       TEXT NOT NULL DEFAULT '',
		warm       INTEGER NOT NULL, -- it took a warm machine
		launches   INTEGER NOT NULL DEFAULT 1,
		seen       INTEGER NOT NULL, -- first in the waiting list
		launched   INTEGER NOT NULL, -- the last launch, and what follows from it
		delivered  INTEGER NOT NULL DEFAULT 0,
		ended      INTEGER NOT NULL DEFAULT 0, -- the machine is gone
		end_reason TEXT NOT NULL DEFAULT '',
		result     TEXT NOT NULL DEFAULT '', -- Forgejo's status, once the job is over
		started    INTEGER NOT NULL DEFAULT 0, -- by Forgejo's clock, like stopped
		stopped    INTEGER NOT NULL DEFAULT 0,
		checked    INTEGER NOT NULL DEFAULT 0 -- when Forgejo was last asked for the result, in vain
	) STRICT;
	CREATE INDEX jobs_launched ON jobs(launched);
	CREATE INDEX jobs_ended ON jobs(ended);
	CREATE TABLE failures (
		id     INTEGER PRIMARY KEY,
		at     INTEGER NOT NULL,
		handle TEXT NOT NULL, -- '' for a warm machine
		pool   TEXT NOT NULL,
		stage  TEXT NOT NULL,
		error  TEXT NOT NULL
	) STRICT;
	CREATE INDEX failures_at ON failures(at);
	CREATE INDEX failures_handle ON failures(handle);
	CREATE TABLE repos (
		id   INTEGER PRIMARY KEY, -- Forgejo's
		name TEXT NOT NULL
	) STRICT;`,
	// Versions of orcjo.ini (config_edit.odin).
	`CREATE TABLE config_versions (
		id   INTEGER PRIMARY KEY,
		at   INTEGER NOT NULL,
		user TEXT NOT NULL, -- '' for a change made on the server
		text TEXT NOT NULL
	) STRICT;`,
	// Pools that take no jobs for now (actions.odin).
	`CREATE TABLE paused_pools (
		pool TEXT PRIMARY KEY,
		user TEXT NOT NULL,
		at   INTEGER NOT NULL
	) STRICT, WITHOUT ROWID;`,
	// Template builds (builds.odin): what was built where, how it ended, and what it wrote.
	`CREATE TABLE builds (
		id         INTEGER PRIMARY KEY,
		handle     TEXT NOT NULL UNIQUE,
		definition TEXT NOT NULL,
		provider   TEXT NOT NULL,
		node       TEXT NOT NULL DEFAULT '',
		why        TEXT NOT NULL, -- the user who asked for it, or '' for the schedule
		started    INTEGER NOT NULL,
		ended      INTEGER NOT NULL DEFAULT 0,
		result     TEXT NOT NULL DEFAULT '', -- ok, failed or stopped, once it has ended
		template   TEXT NOT NULL DEFAULT '', -- the id of the template it made
		error      TEXT NOT NULL DEFAULT '',
		log        TEXT NOT NULL DEFAULT ''
	) STRICT;
	CREATE INDEX builds_started ON builds(started);`,
	// What machines that failed at their job wrote last (machine_log.odin).
	`CREATE TABLE machine_logs (
		id      INTEGER PRIMARY KEY,
		at      INTEGER NOT NULL,
		handle  TEXT NOT NULL, -- the job's
		pool    TEXT NOT NULL,
		machine TEXT NOT NULL, -- provider/id
		node    TEXT NOT NULL DEFAULT '',
		why     TEXT NOT NULL, -- what was wrong with it
		log     TEXT NOT NULL,
		error   TEXT NOT NULL DEFAULT '' -- why there is no log
	) STRICT;
	CREATE INDEX machine_logs_handle ON machine_logs(handle);
	CREATE INDEX machine_logs_at ON machine_logs(at);`,
	// Until when the machine is kept (keep.odin); 0: it went at once.
	`ALTER TABLE machine_logs ADD COLUMN kept INTEGER NOT NULL DEFAULT 0;`,
	// "admin" or "viewer" (auth.odin). Every account there was is an administrator.
	`ALTER TABLE users ADD COLUMN role TEXT NOT NULL DEFAULT 'admin';`,
	// Accounts that sign in with Forgejo: the user's id there, and forgejo_login_rules at that time.
	`ALTER TABLE users ADD COLUMN forgejo_id INTEGER;
	ALTER TABLE users ADD COLUMN forgejo_rules TEXT NOT NULL DEFAULT '';
	CREATE UNIQUE INDEX users_forgejo ON users(forgejo_id);`,
}

// db_open opens (or makes) the database and brings its schema up to date: the web interface's, or
// another one, whose changes follow the same rule.
db_open :: proc(path: string, schema: []cstring = nil) -> (db: Db, err: string) {
	if path != ":memory:" && !os.exists(path) {
		// Make the file first, so only its owner can read it; SQLite gives its side files (-wal,
		// -shm) the same mode.
		f, oerr := os.open(path, {.Write, .Create}, {.Read_User, .Write_User})
		if oerr != nil {
			return {}, fmt.tprintf("cannot create %s: %v", path, oerr)
		}
		os.close(f)
	}
	rc := sqlite3_open_v2(strings.clone_to_cstring(path, context.temp_allocator), &db.handle, OPEN_READWRITE_CREATE, nil)
	defer if err != "" {
		db_close(&db)
	}
	if rc != OK {
		return db, fmt.tprintf("cannot open %s: %s", path, sqlite3_errmsg(db.handle))
	}
	sqlite3_busy_timeout(db.handle, 5000)
	if err = db_exec(db, "PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON;"); err != "" {
		return
	}
	version: i64
	if version, err = db_int(db, "PRAGMA user_version"); err != "" {
		return
	}
	schema := schema if schema != nil else migrations[:]
	if int(version) > len(schema) {
		return db, fmt.tprintf("%s was made by a newer OrcJo (schema %d, this one knows %d)", path, version, len(schema))
	}
	for m, i in schema[version:] {
		sql := fmt.ctprintf("BEGIN IMMEDIATE; %s PRAGMA user_version = %d; COMMIT;", m, int(version) + i + 1)
		if err = db_exec(db, sql); err != "" {
			return db, fmt.tprintf("%s: updating the schema: %s", path, err)
		}
	}
	return db, ""
}

db_close :: proc(db: ^Db) {
	if db.handle != nil {
		sqlite3_close_v2(db.handle)
		db.handle = nil
	}
}

// db_exec runs one or more statements that take no values and return no rows.
db_exec :: proc(db: Db, sql: cstring) -> (err: string) {
	if sqlite3_exec(db.handle, sql, nil, nil, nil) != OK {
		return fmt.tprintf("database: %s", sqlite3_errmsg(db.handle))
	}
	return ""
}

Db_Rows :: struct {
	db:   Db,
	stmt: Sqlite_Stmt,
}

// db_query starts one statement, with a value for each ? in it. Read it with db_next, and always
// end it with db_done.
db_query :: proc(db: Db, sql: cstring, args: ..Db_Value) -> (rows: Db_Rows, err: string) {
	rows.db = db
	if sqlite3_prepare_v2(db.handle, sql, -1, &rows.stmt, nil) != OK {
		return rows, fmt.tprintf("database: %s", sqlite3_errmsg(db.handle))
	}
	for arg, i in args {
		rc: c.int
		switch v in arg {
		case i64:
			rc = sqlite3_bind_int64(rows.stmt, c.int(i + 1), v)
		case string:
			// A nil pointer would bind NULL, not an empty text.
			text := cstring(raw_data(v)) if len(v) > 0 else cstring("")
			rc = sqlite3_bind_text(rows.stmt, c.int(i + 1), text, c.int(len(v)), TRANSIENT)
		}
		if rc != OK {
			err = fmt.tprintf("database: %s", sqlite3_errmsg(db.handle))
			db_done(&rows)
			return
		}
	}
	return rows, ""
}

// db_next moves to the next row; found is false after the last one.
db_next :: proc(rows: ^Db_Rows) -> (found: bool, err: string) {
	switch sqlite3_step(rows.stmt) {
	case ROW:
		return true, ""
	case DONE:
		return false, ""
	}
	return false, fmt.tprintf("database: %s", sqlite3_errmsg(rows.db.handle))
}

db_done :: proc(rows: ^Db_Rows) {
	sqlite3_finalize(rows.stmt) // a nil statement is fine
	rows.stmt = nil
}

db_col_int :: proc(rows: Db_Rows, col: int) -> i64 {
	return sqlite3_column_int64(rows.stmt, c.int(col))
}

// db_col_text copies a text column with context.temp_allocator.
db_col_text :: proc(rows: Db_Rows, col: int) -> string {
	p := sqlite3_column_text(rows.stmt, c.int(col))
	if p == nil {
		return ""
	}
	return strings.clone(string(p[:sqlite3_column_bytes(rows.stmt, c.int(col))]), context.temp_allocator)
}

// db_run runs a statement that returns no rows, and says how many rows it changed.
db_run :: proc(db: Db, sql: cstring, args: ..Db_Value) -> (changed: int, err: string) {
	rows: Db_Rows
	if rows, err = db_query(db, sql, ..args); err != "" {
		return
	}
	defer db_done(&rows)
	if _, err = db_next(&rows); err != "" {
		return
	}
	return int(sqlite3_changes(db.handle)), ""
}

// db_int returns the first column of the first row, or 0 if there is none.
db_int :: proc(db: Db, sql: cstring, args: ..Db_Value) -> (v: i64, err: string) {
	rows: Db_Rows
	if rows, err = db_query(db, sql, ..args); err != "" {
		return
	}
	defer db_done(&rows)
	found: bool
	if found, err = db_next(&rows); found {
		v = db_col_int(rows, 0)
	}
	return
}
