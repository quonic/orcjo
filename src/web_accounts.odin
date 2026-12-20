package orcjo

// The pages on which administrators manage the accounts of others. See auth.odin for what they do.

import "core:strings"

// Account_Form is what someone sent with a form that could not be done. Passwords are not kept.
Account_Form :: struct {
	name, role, problem: string,
}

accounts_view :: proc(list: []Account, s: Session, f: Account_Form, now: i64) -> Page {
	b := page_builder()
	if f.name == "" {
		account_problem(&b, f.problem)
	}
	html(&b, `<section class="card"><h2>Accounts</h2><div class="scroll"><table><thead><tr><th>User name</th><th>May</th><th>Made</th><th>Last seen</th><th></th></tr></thead><tbody>`)
	for a in list {
		html(&b, `<tr><td><strong>{}</strong></td><td>{}</td><td class="time">{} ago</td><td class="time">`, a.name, "change everything (administrator)" if a.admin else "look (viewer)", short_duration(now - a.created))
		if a.last_seen > 0 {
			html(&b, `{} ago`, short_duration(now - a.last_seen))
		} else {
			html(&b, `<span class="empty">not signed in</span>`)
		}
		if a.name == s.user {
			html(&b, `</td><td><a href="/account">Your account</a></td></tr>`)
		} else {
			html(&b, `</td><td><a href="/accounts/edit?name={}" aria-label="Change account {}">Change</a></td></tr>`, url_escape_string(a.name), a.name)
		}
	}
	html(&b, `</tbody></table></div></section><section class="card form"><h2>Add an account</h2>`)
	if f.name != "" {
		account_problem(&b, f.problem)
	}
	html(&b, `<form method="post" action="/accounts"><label>User name<input name="name" value="{}" autocomplete="off" autocapitalize="none" spellcheck="false" maxlength="64" required></label>`, f.name)
	role_field(&b, f.role == ROLE_ADMIN)
	html(
		&b,
		`<label>Password, at least {} characters<input type="password" name="password" autocomplete="new-password" minlength="{}" required><small>They can change it on their account page.</small></label>
<label>Password again<input type="password" name="repeated" autocomplete="new-password" required></label>`,
		PASSWORD_MIN, PASSWORD_MIN,
	)
	own_field(&b)
	html(&b, `<button class="primary">Add the account</button></form></section>`)
	return Page{title = "Accounts", live = strings.to_string(b)}
}

account_view :: proc(a: Account, f: Account_Form) -> Page {
	b := page_builder()
	html(&b, `<section class="card form"><h2>Account {}</h2>`, a.name)
	account_problem(&b, f.problem)
	html(&b, `<form method="post" action="/accounts/edit"><input type="hidden" name="name" value="{}">`, a.name)
	role_field(&b, a.admin if f.role == "" else f.role == ROLE_ADMIN)
	html(
		&b,
		`<label>New password<input type="password" name="password" autocomplete="new-password" minlength="{}"><small>Empty: it stays as it is. A new one signs them out everywhere.</small></label>
<label>New password again<input type="password" name="repeated" autocomplete="new-password"></label>`,
		PASSWORD_MIN,
	)
	own_field(&b)
	html(&b, `<div class="buttons"><button class="primary">Save</button><button name="remove" value="1">Remove this account</button><a href="/accounts">Cancel</a></div></form></section>`)
	return Page{title = "Accounts", fixed = `<p class="back"><a href="/accounts">Accounts</a></p>`, live = strings.to_string(b)}
}

@(private = "file")
account_problem :: proc(b: ^strings.Builder, problem: string) {
	if problem != "" {
		html(b, `<p class="notice critical" role="alert">{}</p>`, problem)
	}
}

@(private = "file")
role_field :: proc(b: ^strings.Builder, admin: bool) {
	html(
		b,
		`<label>They may<select name="role"><option value="viewer"{}>look at everything but the configuration (viewer)</option><option value="admin"{}>change everything (administrator)</option></select><small>A viewer sees the names of all repositories and jobs that OrcJo runs, also of private ones, and the logs of builds and of machines that failed.</small></label>`,
		Raw("") if admin else Raw(" selected"), Raw(" selected") if admin else Raw(""),
	)
}

@(private = "file")
own_field :: proc(b: ^strings.Builder) {
	html(b, `<label>Your own password<input type="password" name="own" autocomplete="current-password" required></label>`)
}
