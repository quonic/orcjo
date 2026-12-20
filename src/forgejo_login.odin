package orcjo

// Signing in to the web interface with a Forgejo account: OAuth2's authorization code flow, with
// OrcJo as an application that is registered in Forgejo.
//
// 1. /login/forgejo sends the browser to Forgejo, and leaves it a cookie with a random state and the
//    PKCE verifier. The server remembers nothing, so strangers can't fill its memory.
// 2. Forgejo sends the browser back to /login/forgejo/callback with a code and the state. It must be
//    the cookie's: otherwise another site could sign someone in to an account that is not theirs.
// 3. OrcJo asks Forgejo whose code that is, and forgets Forgejo's token right away.
//
// [web] forgejo_admins and forgejo_viewers decide what the person may do, at each sign-in.

import "core:crypto"
import "core:crypto/hash"
import "core:encoding/base64"
import "core:encoding/ini"
import "core:encoding/json"
import "core:fmt"
import "core:strconv"
import "core:strings"

FORGEJO_LOGIN_TIMEOUT :: 5 // seconds for each of the two requests: the web thread waits for them
FORGEJO_LOGIN_AGE :: 600 // seconds the browser has to come back
FORGEJO_CALLBACK :: "/login/forgejo/callback"

// Forgejo_Login: the part of the [web] section about it. client_id is "" if it is off.
Forgejo_Login :: struct {
	url:       string, // Forgejo's, as [forgejo] url has it
	callback:  string, // where Forgejo sends the browser back to
	client_id: string,
	secret:    string,
	admins:    []string, // users, organizations, and teams as ORG:TEAM
	viewers:   []string, // the same, or * for everyone with an account in Forgejo
}

// Forgejo_User is who signed in, as Forgejo says.
Forgejo_User :: struct {
	id:     i64,
	name:   string,
	groups: []string, // their organizations as ORG, and their teams as ORG:team
}

// forgejo_login_config reads the settings from [web].
forgejo_login_config :: proc(m: ini.Map, forgejo_url: string, web: Web_Config, getenv: proc(key: string) -> string) -> (l: Forgejo_Login, err: string) {
	l.admins = split_list(ini_get(m, "web", "forgejo_admins"))
	l.viewers = split_list(ini_get(m, "web", "forgejo_viewers"))
	l.client_id = strings.clone(ini_get(m, "web", "forgejo_client_id"))
	if l.client_id == "" {
		if len(l.admins) + len(l.viewers) > 0 || ini_get(m, "web", "forgejo_client_secret_env") != "" || ini_get(m, "web", "forgejo_client_secret_file") != "" {
			return {}, "config: [web] forgejo_client_id is required to sign in with Forgejo"
		}
		return {}, ""
	}
	if l.secret, err = ini_secret(m, "web", "forgejo_client_secret", getenv); err != "" {
		return {}, err
	}
	l.secret = strings.clone(l.secret)
	if web.url == "" {
		return {}, "config: [web] url is required to sign in with Forgejo: Forgejo sends the browser back there"
	}
	if len(l.admins) + len(l.viewers) == 0 {
		return {}, "config: [web] forgejo_admins or forgejo_viewers is required to sign in with Forgejo: they say who may"
	}
	for list, i in ([2][]string{l.admins, l.viewers}) {
		for entry in list {
			if entry == "*" && i == 1 {
				continue
			}
			if !valid_forgejo_entry(entry) {
				return {}, fmt.tprintf("config: [web] %s: expected names of users, organizations or teams (ORG:TEAM), got %q", "forgejo_admins" if i == 0 else "forgejo_viewers", entry)
			}
		}
	}
	l.url = strings.clone(strings.trim_right(forgejo_url, "/"))
	l.callback = strings.concatenate({web.url, FORGEJO_CALLBACK})
	return
}

@(private = "file")
valid_forgejo_entry :: proc(entry: string) -> bool {
	name, colon, team := strings.partition(entry, ":")
	return valid_user_name(name) && (colon == "" || valid_user_name(team))
}

// forgejo_login_rules stands for the settings that decide who is who. Accounts keep it, so that a
// session from before such a change ends with it.
forgejo_login_rules :: proc(l: Forgejo_Login) -> string {
	if l.client_id == "" {
		return ""
	}
	list :: proc(names: []string) -> string {return strings.join(names, ",", context.temp_allocator)}
	return sha256_hex(strings.join({l.url, l.client_id, list(l.admins), list(l.viewers)}, "\n", context.temp_allocator))
}

@(private = "file")
sha256_hex :: proc(text: string) -> string {
	digest: [32]u8
	hash.hash_string_to_buffer(.SHA256, text, digest[:])
	b := strings.builder_make(context.temp_allocator)
	for x in digest {
		fmt.sbprintf(&b, "%02x", x)
	}
	return strings.to_string(b)
}

// forgejo_login_role says what someone may do: admins, viewers, or neither. Forgejo does not tell
// upper case from lower in names, and a user and an organization can't have the same one.
forgejo_login_role :: proc(l: Forgejo_Login, u: Forgejo_User) -> (admin, allowed: bool) {
	has :: proc(list: []string, u: Forgejo_User) -> bool {
		for entry in list {
			if entry == "*" || strings.equal_fold(entry, u.name) {
				return true
			}
			for group in u.groups {
				if strings.equal_fold(entry, group) {
					return true
				}
			}
		}
		return false
	}
	admin = has(l.admins, u)
	return admin, admin || has(l.viewers, u)
}

// forgejo_login_start makes the address to send the browser to, and what its cookie keeps.
forgejo_login_start :: proc(l: Forgejo_Login) -> (address, cookie: string) {
	state, verifier := random_hex(16), random_hex(32)
	digest: [32]u8
	hash.hash_string_to_buffer(.SHA256, verifier, digest[:])
	challenge := base64.encode(digest[:], allocator = context.temp_allocator)
	challenge, _ = strings.replace_all(strings.trim_right(challenge, "="), "+", "-", context.temp_allocator)
	challenge, _ = strings.replace_all(challenge, "/", "_", context.temp_allocator)
	query := form_encode({
		{"client_id", l.client_id}, {"redirect_uri", l.callback}, {"response_type", "code"}, {"scope", "openid profile groups"},
		{"state", state}, {"code_challenge", challenge}, {"code_challenge_method", "S256"},
	})
	return fmt.tprintf("%s/login/oauth/authorize?%s", l.url, query), fmt.tprintf("%s.%s", state, verifier)
}

// forgejo_login_verifier returns the cookie's verifier if its state is the one that came back.
forgejo_login_verifier :: proc(cookie, state: string) -> (verifier: string, ok: bool) {
	want, dot, rest := strings.partition(cookie, ".")
	if dot == "" || len(want) != 32 || crypto.compare_constant_time(transmute([]u8)want, transmute([]u8)state) != 1 {
		return "", false
	}
	return rest, true
}

// forgejo_login_user asks Forgejo whose code this is. Nothing it returns in err is a secret.
forgejo_login_user :: proc(l: Forgejo_Login, transport: proc(req: Http_Request) -> (Http_Response, string), code, verifier: string) -> (u: Forgejo_User, err: string) {
	Token :: struct {
		access_token, error, error_description: string,
	}
	token: Token
	form := form_encode({
		{"grant_type", "authorization_code"}, {"client_id", l.client_id}, {"client_secret", l.secret}, {"code", code},
		{"redirect_uri", l.callback}, {"code_verifier", verifier},
	})
	resp, terr := transport({
		method   = "POST",
		url      = strings.concatenate({l.url, "/login/oauth/access_token"}, context.temp_allocator),
		headers  = {"Content-Type: application/x-www-form-urlencoded", "Accept: application/json"},
		body     = transmute([]u8)form,
		timeout  = FORGEJO_LOGIN_TIMEOUT,
		body_max = 64 << 10,
	})
	if terr != "" {
		return {}, terr
	}
	jerr := json.unmarshal(resp.body, &token, allocator = context.temp_allocator)
	switch {
	case token.error != "": return {}, fmt.tprintf("Forgejo refuses: %q (%q)", truncate(token.error, 100), truncate(token.error_description, 200))
	case resp.status != 200: return {}, fmt.tprintf("Forgejo answers HTTP %d", resp.status)
	case jerr != nil || token.access_token == "": return {}, "Forgejo's answer has no token"
	}
	for ch in token.access_token { // it goes into a header
		if ch <= ' ' || ch > '~' {
			return {}, "Forgejo's answer has no token that can be used"
		}
	}

	Info :: struct {
		sub, preferred_username: string,
		groups:                  []string,
	}
	info: Info
	resp, terr = transport({
		method   = "GET",
		url      = strings.concatenate({l.url, "/login/oauth/userinfo"}, context.temp_allocator),
		headers  = {fmt.tprintf("Authorization: Bearer %s", token.access_token), "Accept: application/json"},
		timeout  = FORGEJO_LOGIN_TIMEOUT,
		body_max = 1 << 20,
	})
	if terr != "" {
		return {}, terr
	}
	if resp.status != 200 {
		return {}, fmt.tprintf("Forgejo answers HTTP %d to the question who this is", resp.status)
	}
	jerr = json.unmarshal(resp.body, &info, allocator = context.temp_allocator)
	id, id_ok := strconv.parse_i64(info.sub, 10)
	for ch in info.sub { // no sign, no _
		id_ok &= ch >= '0' && ch <= '9'
	}
	if jerr != nil || !id_ok || id <= 0 || !valid_user_name(info.preferred_username) {
		return {}, "Forgejo's answer does not say who this is"
	}
	return {id = id, name = info.preferred_username, groups = info.groups}, ""
}
