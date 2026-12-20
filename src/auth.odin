package orcjo

// Who may use the web interface: local accounts with passwords, and their sessions. An account is an
// administrator's, or a viewer's, who sees what OrcJo does and can change nothing.
//
// The first account is made on the setup page, which asks for a code that OrcJo writes to its log.
// The page opens when there are no accounts, or when a file called "setup" is in the data
// directory at start, the way back in when the password is lost.
//
// Only the web thread uses this, so there are no locks.

import "core:crypto"
import "core:crypto/argon2id"
import "core:crypto/hash"
import "core:encoding/hex"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"

SESSION_IDLE :: 7 * 24 * 3600 // seconds without a request before a session ends
SESSION_MAX :: 30 * 24 * 3600 // seconds after which a session ends regardless
SESSION_TOUCH :: 60 // last_seen is written at most this often
PASSWORD_MIN :: 12 // characters
PASSWORD_MAX :: 256 // bytes
FAILS_MAX :: 10 // wrong passwords or codes one address may try per FAILS_WINDOW
FAILS_WINDOW :: 15 * 60 // seconds
FAILS_KEPT :: 1000 // addresses remembered

Auth :: struct {
	db:         Db,
	setup_code: string, // what the setup page asks for (heap); "" while the page is closed
	setup_file: string, // path of the file that opens the setup page
	fails:      map[string]Fails, // client address -> its recent failures (keys heap-owned)
	dummy_hash: string, // checked for unknown names, so they take as long as known ones (heap)
}

Fails :: struct {
	count: int,
	since: i64, // unix time of the first one
}

Session :: struct {
	user_id:    i64,
	user:       string,
	admin:      bool,
	token_hash: string,
}

ROLE_ADMIN :: "admin"
ROLE_VIEWER :: "viewer"

Account :: struct {
	name:      string,
	admin:     bool,
	created:   i64, // unix time
	last_seen: i64, // of the sessions it has now; 0: it is signed in nowhere
}

auth_open :: proc(data_dir: string) -> (a: Auth, err: string) {
	if a.db, err = db_open(data_dir if data_dir == ":memory:" else join_path(data_dir, "orcjo.db")); err != "" {
		return
	}
	defer if err != "" {
		db_close(&a.db)
	}
	a.setup_file = join_path(data_dir, "setup", context.allocator)
	dummy: string
	if dummy, err = hash_password("no such user"); err != "" {
		return
	}
	a.dummy_hash = strings.clone(dummy)
	users: i64
	if users, err = db_int(a.db, "SELECT count(*) FROM users"); err != "" {
		return
	}
	if users == 0 || os.exists(a.setup_file) {
		a.setup_code = random_hex(8, context.allocator)
	}
	return a, ""
}

auth_close :: proc(a: ^Auth) {
	db_close(&a.db)
	delete(a.setup_code)
	delete(a.setup_file)
	delete(a.dummy_hash)
	for k in a.fails {
		delete(k)
	}
	delete(a.fails)
}

join_path :: proc(dir, name: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({strings.trim_right(dir, "/"), "/", name}, allocator)
}

random_hex :: proc(bytes: int, allocator := context.temp_allocator) -> string {
	buf := make([]u8, bytes, context.temp_allocator)
	crypto.rand_bytes(buf)
	return string(hex.encode(buf, allocator))
}

// ---- passwords: "argon2id:<KiB>:<passes>:<lanes>:<salt hex>:<hash hex>" ----

hash_password :: proc(password: string) -> (stored: string, err: string) {
	salt: [argon2id.RECOMMENDED_SALT_SIZE]u8
	crypto.rand_bytes(salt[:])
	out: [argon2id.RECOMMENDED_TAG_SIZE]u8
	params := argon2id.PARAMS_OWASP
	if argon2id.derive(&params, transmute([]u8)password, salt[:], out[:]) != nil {
		return "", "out of memory"
	}
	ta := context.temp_allocator
	return fmt.tprintf("argon2id:%d:%d:%d:%s:%s", params.memory_size, params.passes, params.parallelism, string(hex.encode(salt[:], ta)), string(hex.encode(out[:], ta))), ""
}

check_password :: proc(stored, password: string) -> bool {
	f := strings.split(stored, ":", context.temp_allocator)
	if len(f) != 6 || f[0] != "argon2id" || len(password) > PASSWORD_MAX {
		return false
	}
	memory := strconv.parse_uint(f[1], 10) or_return
	passes := strconv.parse_uint(f[2], 10) or_return
	lanes := strconv.parse_uint(f[3], 10) or_return
	salt, salt_err := hex.decode(transmute([]u8)f[4], context.temp_allocator)
	want, want_err := hex.decode(transmute([]u8)f[5], context.temp_allocator)
	if salt_err != nil || want_err != nil || len(want) != argon2id.RECOMMENDED_TAG_SIZE {
		return false
	}
	params := argon2id.Parameters{memory_size = u32(memory), passes = u32(passes), parallelism = u32(lanes)}
	got: [argon2id.RECOMMENDED_TAG_SIZE]u8
	if argon2id.derive(&params, transmute([]u8)password, salt, got[:]) != nil {
		return false
	}
	return crypto.compare_constant_time(got[:], want) == 1
}

// password_problem says why a new password can't be used, or "".
password_problem :: proc(password, repeated: string) -> string {
	switch {
	case strings.rune_count(password) < PASSWORD_MIN:
		return fmt.tprintf("Use a password of at least %d characters.", PASSWORD_MIN)
	case len(password) > PASSWORD_MAX:
		return fmt.tprintf("Use a password of at most %d characters.", PASSWORD_MAX)
	case password != repeated:
		return "The two passwords are not the same."
	}
	return ""
}

valid_user_name :: proc(name: string) -> bool {
	if name == "" || len(name) > 64 {
		return false
	}
	for ch in name {
		switch ch {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '-', '_', '.', '@':
		case:
			return false
		}
	}
	return true
}

// ---- failure limit ----

// auth_blocked: whether an address has failed so often that its next try is refused.
auth_blocked :: proc(a: ^Auth, client: string, now: i64) -> bool {
	f, found := a.fails[client]
	return found && now - f.since < FAILS_WINDOW && f.count >= FAILS_MAX
}

@(private = "file")
auth_failed :: proc(a: ^Auth, client: string, now: i64) {
	if f, found := &a.fails[client]; found && now - f.since < FAILS_WINDOW {
		f.count += 1
		return
	}
	if len(a.fails) >= FAILS_KEPT {
		forget_fails(a, proc(f: Fails, now: i64) -> bool {return now - f.since >= FAILS_WINDOW}, now)
	}
	if len(a.fails) >= FAILS_KEPT {
		forget_fails(a, proc(f: Fails, now: i64) -> bool {return true}, now)
	}
	key_put(&a.fails, client, Fails{count = 1, since = now})
}

@(private = "file")
forget_fails :: proc(a: ^Auth, drop: proc(f: Fails, now: i64) -> bool, now: i64) {
	gone := make([dynamic]string, 0, len(a.fails), context.temp_allocator)
	for k, f in a.fails {
		if drop(f, now) {
			append(&gone, k)
		}
	}
	for k in gone {
		key_drop(&a.fails, k)
	}
}

// ---- accounts and sessions ----
// Messages returned as `problem` are for the person at the browser. What went wrong inside is
// logged instead, and they get INTERNAL_PROBLEM.

INTERNAL_PROBLEM :: "OrcJo could not do that. Its log says why."
BLOCKED_PROBLEM :: "Too many failed tries. Wait 15 minutes, then try again."

@(private = "file")
internal :: proc(err: string) -> string {
	log.errorf("web: %s", err)
	return INTERNAL_PROBLEM
}

// auth_setup makes an administrator's account (or gives an existing account a new password and makes
// it an administrator's), closes the setup page and signs the account in.
auth_setup :: proc(a: ^Auth, client, code, name, password, repeated: string, now: i64) -> (token: string, problem: string) {
	if a.setup_code == "" {
		return "", "Setup is already done."
	}
	if auth_blocked(a, client, now) {
		return "", BLOCKED_PROBLEM
	}
	if crypto.compare_constant_time(transmute([]u8)strings.trim_space(code), transmute([]u8)a.setup_code) != 1 {
		auth_failed(a, client, now)
		return "", "That is not the setup code. Look for \"setup code\" in OrcJo's log."
	}
	if !valid_user_name(name) {
		return "", "Use only letters, digits and . _ - @ in the user name."
	}
	if problem = password_problem(password, repeated); problem != "" {
		return "", problem
	}
	stored, err := hash_password(password)
	if err == "" {
		_, err = db_run(a.db, "INSERT INTO users (name, password, created, role) VALUES (?, ?, ?, ?) ON CONFLICT (name) DO UPDATE SET password = excluded.password, role = excluded.role", name, stored, now, ROLE_ADMIN)
	}
	user_id: i64
	if err == "" {
		user_id, err = db_int(a.db, "SELECT id FROM users WHERE name = ?", name)
	}
	if err == "" {
		_, err = db_run(a.db, "DELETE FROM sessions WHERE user_id = ?", user_id)
	}
	if err != "" {
		return "", internal(err)
	}
	if os.exists(a.setup_file) {
		if rerr := os.remove(a.setup_file); rerr != nil {
			log.warnf("web: cannot remove %s (%v): remove it, or the setup page opens again at the next start", a.setup_file, rerr)
		}
	}
	delete(a.setup_code)
	a.setup_code = ""
	log.infof("web: setup made the account %q (from %s)", name, client)
	return session_start(a, user_id, now)
}

auth_login :: proc(a: ^Auth, client, name, password: string, now: i64) -> (token: string, problem: string) {
	if auth_blocked(a, client, now) {
		return "", BLOCKED_PROBLEM
	}
	user_id, stored, err := user_password(a, name)
	if err != "" {
		return "", internal(err)
	}
	known := user_id != 0
	if !check_password(stored if known else a.dummy_hash, password) || !known {
		auth_failed(a, client, now)
		log.warnf("web: failed sign-in from %s", client)
		return "", "The user name or password is wrong."
	}
	key_drop(&a.fails, client)
	log.infof("web: %q signed in from %s", name, client)
	return session_start(a, user_id, now)
}

@(private = "file")
user_password :: proc(a: ^Auth, name: string) -> (id: i64, stored: string, err: string) {
	rows: Db_Rows
	if rows, err = db_query(a.db, "SELECT id, password FROM users WHERE name = ?", name); err != "" {
		return
	}
	defer db_done(&rows)
	found: bool
	if found, err = db_next(&rows); found {
		id, stored = db_col_int(rows, 0), db_col_text(rows, 1)
	}
	return
}

// The database keeps only a hash of the token, so a copy of it can't be used to sign in.
@(private = "file")
hash_token :: proc(token: string) -> string {
	digest: [32]u8
	hash.hash_string_to_buffer(.SHA256, token, digest[:])
	return string(hex.encode(digest[:], context.temp_allocator))
}

@(private = "file")
session_start :: proc(a: ^Auth, user_id: i64, now: i64) -> (token: string, problem: string) {
	token = random_hex(32)
	_, err := db_run(a.db, "DELETE FROM sessions WHERE last_seen <= ? OR created <= ?", now - SESSION_IDLE, now - SESSION_MAX)
	if err == "" {
		_, err = db_run(a.db, "INSERT INTO sessions (token_hash, user_id, created, last_seen) VALUES (?, ?, ?, ?)", hash_token(token), user_id, now, now)
	}
	if err != "" {
		return "", internal(err)
	}
	return token, ""
}

// session_find returns the session a cookie's token belongs to, if it is still good.
session_find :: proc(a: ^Auth, token: string, now: i64) -> (s: Session, ok: bool) {
	if token == "" {
		return {}, false
	}
	key := hash_token(token)
	last_seen: i64
	{
		rows, err := db_query(
			a.db,
			"SELECT u.id, u.name, s.last_seen, u.role FROM sessions s JOIN users u ON u.id = s.user_id WHERE s.token_hash = ? AND s.last_seen > ? AND s.created > ?",
			key,
			now - SESSION_IDLE,
			now - SESSION_MAX,
		)
		defer db_done(&rows)
		if err == "" {
			ok, err = db_next(&rows)
		}
		if err != "" {
			internal(err)
			return {}, false
		}
		if !ok {
			return {}, false
		}
		s = Session{user_id = db_col_int(rows, 0), user = db_col_text(rows, 1), admin = db_col_text(rows, 3) == ROLE_ADMIN, token_hash = key}
		last_seen = db_col_int(rows, 2)
	}
	if now - last_seen >= SESSION_TOUCH {
		if _, err := db_run(a.db, "UPDATE sessions SET last_seen = ? WHERE token_hash = ?", now, key); err != "" {
			internal(err)
		}
	}
	return s, true
}

session_end :: proc(a: ^Auth, s: Session) -> (problem: string) {
	if _, err := db_run(a.db, "DELETE FROM sessions WHERE token_hash = ?", s.token_hash); err != "" {
		return internal(err)
	}
	return ""
}

// confirm_password asks a signed-in user for their password again, before something far-reaching.
confirm_password :: proc(a: ^Auth, s: Session, client, password: string, now: i64) -> (problem: string) {
	if auth_blocked(a, client, now) {
		return BLOCKED_PROBLEM
	}
	_, stored, err := user_password(a, s.user)
	if err != "" {
		return internal(err)
	}
	if !check_password(stored, password) {
		auth_failed(a, client, now)
		return "The password is wrong."
	}
	return ""
}

// change_password also ends the account's other sessions.
change_password :: proc(a: ^Auth, s: Session, client, old, password, repeated: string, now: i64) -> (problem: string) {
	if auth_blocked(a, client, now) {
		return BLOCKED_PROBLEM
	}
	_, stored, err := user_password(a, s.user)
	if err != "" {
		return internal(err)
	}
	if !check_password(stored, old) {
		auth_failed(a, client, now)
		return "The current password is wrong."
	}
	if problem = password_problem(password, repeated); problem != "" {
		return
	}
	if stored, err = hash_password(password); err == "" {
		_, err = db_run(a.db, "UPDATE users SET password = ? WHERE id = ?", stored, s.user_id)
	}
	if err == "" {
		_, err = db_run(a.db, "DELETE FROM sessions WHERE user_id = ? AND token_hash <> ?", s.user_id, s.token_hash)
	}
	if err != "" {
		return internal(err)
	}
	log.infof("web: %q changed their password from %s", s.user, client)
	return ""
}

// ---- other people's accounts ----
// The caller has checked that s is an administrator's. Each change asks for their password again, and
// nobody changes their own account here: so there is always an administrator left.

accounts_list :: proc(a: ^Auth, now: i64) -> (list: []Account, err: string) {
	rows: Db_Rows
	rows, err = db_query(a.db, "SELECT u.name, u.role, u.created, coalesce(max(s.last_seen), 0) FROM users u LEFT JOIN sessions s ON s.user_id = u.id AND s.last_seen > ? AND s.created > ? GROUP BY u.id ORDER BY u.name", now - SESSION_IDLE, now - SESSION_MAX)
	defer db_done(&rows)
	out := make([dynamic]Account, 0, 8, context.temp_allocator)
	for err == "" {
		more: bool
		if more, err = db_next(&rows); !more {
			break
		}
		append(&out, Account{name = db_col_text(rows, 0), admin = db_col_text(rows, 1) == ROLE_ADMIN, created = db_col_int(rows, 2), last_seen = db_col_int(rows, 3)})
	}
	return out[:], err
}

account_add :: proc(a: ^Auth, s: Session, client, own_password, name, role, password, repeated: string, now: i64) -> (problem: string) {
	if !valid_user_name(name) {
		return "Use only letters, digits and . _ - @ in the user name."
	}
	if role != ROLE_ADMIN && role != ROLE_VIEWER {
		return "Choose what the account may do."
	}
	if problem = password_problem(password, repeated); problem != "" {
		return
	}
	if problem = confirm_password(a, s, client, own_password, now); problem != "" {
		return
	}
	stored, err := hash_password(password)
	added: int
	if err == "" {
		added, err = db_run(a.db, "INSERT INTO users (name, password, created, role) VALUES (?, ?, ?, ?) ON CONFLICT (name) DO NOTHING", name, stored, now, role)
	}
	if err != "" {
		return internal(err)
	}
	if added == 0 {
		return fmt.tprintf("There is an account %s already.", name)
	}
	log.infof("web: %q made the account %q (%s) from %s", s.user, name, role, client)
	return ""
}

// account_change gives an account another role, and a new password if there is one; that ends its
// sessions.
account_change :: proc(a: ^Auth, s: Session, client, own_password, name, role, password, repeated: string, now: i64) -> (problem: string) {
	if role != ROLE_ADMIN && role != ROLE_VIEWER {
		return "Choose what the account may do."
	}
	if password != "" || repeated != "" {
		if problem = password_problem(password, repeated); problem != "" {
			return
		}
	}
	id: i64
	if id, problem = account_may_change(a, s, client, own_password, name, now); problem != "" {
		return
	}
	// The role first: if something fails half way, nobody has kept more rights than they should.
	_, err := db_run(a.db, "UPDATE users SET role = ? WHERE id = ?", role, id)
	if err == "" && password != "" {
		stored: string
		stored, err = hash_password(password)
		if err == "" {
			_, err = db_run(a.db, "UPDATE users SET password = ? WHERE id = ?", stored, id)
		}
		if err == "" {
			_, err = db_run(a.db, "DELETE FROM sessions WHERE user_id = ?", id)
		}
	}
	if err != "" {
		return internal(err)
	}
	log.infof("web: %q changed the account %q (%s%s) from %s", s.user, name, role, ", new password" if password != "" else "", client)
	return ""
}

account_remove :: proc(a: ^Auth, s: Session, client, own_password, name: string, now: i64) -> (problem: string) {
	id: i64
	if id, problem = account_may_change(a, s, client, own_password, name, now); problem != "" {
		return
	}
	if _, err := db_run(a.db, "DELETE FROM users WHERE id = ?", id); err != "" { // its sessions go with it
		return internal(err)
	}
	log.infof("web: %q removed the account %q from %s", s.user, name, client)
	return ""
}

@(private = "file")
account_may_change :: proc(a: ^Auth, s: Session, client, own_password, name: string, now: i64) -> (id: i64, problem: string) {
	err: string
	if id, _, err = user_password(a, name); err != "" {
		return 0, internal(err)
	}
	switch id {
	case 0:
		return 0, fmt.tprintf("There is no account %s any more.", name)
	case s.user_id:
		return 0, "You can't change your own account here. Another administrator can."
	}
	return id, confirm_password(a, s, client, own_password, now)
}

auth_has_users :: proc(a: ^Auth) -> bool {
	n, err := db_int(a.db, "SELECT count(*) FROM users")
	if err != "" {
		internal(err)
	}
	return n > 0
}
