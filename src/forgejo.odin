package orcjo

// Forgejo API client (Forgejo >= 15): waiting jobs, and ephemeral runner registration.
// A scope is the API path prefix: "admin" (global), "orgs/<org>", "repos/<owner>/<repo>", "user".

import "core:encoding/json"
import "core:fmt"
import "core:strings"

Forgejo :: struct {
	base:      string, // https://host/api/v1
	auth:      string, // "Authorization: token ..."
	transport: proc(req: Http_Request) -> (Http_Response, string), // http_do; tests replace it
}

Fj_Job :: struct {
	id:       i64,
	run_id:   i64,
	attempt:  i64,
	handle:   string,
	repo_id:  i64,
	owner_id: i64,
	name:     string,
	runs_on:  []string,
	status:   string, // waiting | running | ...
	html_url: string,
}

Fj_Runner :: struct {
	id:        i64,
	uuid:      string,
	name:        string,
	description: string,
	status:    string, // idle | active | offline
	ephemeral: bool,
	labels:    []string,
}

Fj_New_Runner :: struct {
	id:    i64,
	uuid:  string,
	token: string,
}

forgejo_make :: proc(url, token: string, allocator := context.allocator) -> Forgejo {
	u := strings.trim_right(url, "/")
	return Forgejo {
		base = strings.concatenate({u, "/api/v1"}, allocator),
		auth = fmt.aprintf("Authorization: token %s", token, allocator = allocator),
		transport = http_do,
	}
}

// fj_call: status is returned so callers can treat 404 as "gone".
fj_call :: proc(f: Forgejo, method, path: string, out: ^$T, body: string = "") -> (status: int, err: string) {
	headers := make([dynamic]string, 0, 3, context.temp_allocator)
	append(&headers, f.auth, "Accept: application/json")
	req_body: []u8
	if body != "" {
		append(&headers, "Content-Type: application/json")
		req_body = transmute([]u8)body
	}
	resp, herr := f.transport({method = method, url = fmt.tprintf("%s/%s", f.base, path), headers = headers[:], body = req_body})
	if herr != "" {
		return 0, herr
	}
	if resp.status < 200 || resp.status > 299 {
		return resp.status, fmt.tprintf("Forgejo %s %s: HTTP %d: %s", method, path, resp.status, truncate(string(resp.body), 200))
	}
	if out != nil && len(resp.body) > 0 && string(resp.body) != "null" {
		if jerr := json.unmarshal(resp.body, out, allocator = context.temp_allocator); jerr != nil {
			return resp.status, fmt.tprintf("Forgejo %s %s: bad JSON (%v)", method, path, jerr)
		}
	}
	return resp.status, ""
}

// fj_waiting_jobs lists jobs in scope whose runs-on labels are all within labels.
fj_waiting_jobs :: proc(f: Forgejo, scope: string, labels: []string) -> (jobs: []Fj_Job, err: string) {
	q := url_escape_string(strings.join(labels, ",", context.temp_allocator))
	_, err = fj_call(f, "GET", fmt.tprintf("%s/actions/runners/jobs?labels=%s", scope, q), &jobs)
	return
}

fj_create_runner :: proc(f: Forgejo, scope, name, description: string) -> (r: Fj_New_Runner, err: string) {
	Req :: struct {
		name:        string,
		description: string,
		ephemeral:   bool,
	}
	data, merr := json.marshal(Req{name = name, description = description, ephemeral = true}, allocator = context.temp_allocator)
	if merr != nil {
		return {}, "marshal runner request"
	}
	_, err = fj_call(f, "POST", fmt.tprintf("%s/actions/runners", scope), &r, string(data))
	if err == "" && (r.uuid == "" || r.token == "") {
		err = "Forgejo returned a runner without uuid/token"
	}
	return
}

// fj_get_runner: found=false (and no error) when the runner no longer exists.
fj_get_runner :: proc(f: Forgejo, scope: string, id: i64) -> (r: Fj_Runner, found: bool, err: string) {
	status: int
	status, err = fj_call(f, "GET", fmt.tprintf("%s/actions/runners/%d", scope, id), &r)
	if status == 404 {
		return {}, false, ""
	}
	return r, err == "", err
}

// fj_repo_name returns a repository's "owner/name" from its ID (needs read:repository).
fj_repo_name :: proc(f: Forgejo, id: i64) -> (full_name: string, err: string) {
	Repo :: struct {
		full_name: string,
	}
	r: Repo
	if _, err = fj_call(f, "GET", fmt.tprintf("repositories/%d", id), &r); err != "" {
		return
	}
	if r.full_name == "" {
		return "", fmt.tprintf("Forgejo: repository %d has no full_name", id)
	}
	return r.full_name, ""
}

// fj_job_status returns a job's status: waiting, blocked, running, success, failure, cancelled
// or skipped (needs read:repository).
fj_job_status :: proc(f: Forgejo, repo: string, job_id: i64) -> (status: string, err: string) {
	Job :: struct {
		status: string,
	}
	j: Job
	if _, err = fj_call(f, "GET", fmt.tprintf("repos/%s/actions/jobs/%d", repo, job_id), &j); err != "" {
		return
	}
	return j.status, ""
}

fj_delete_runner :: proc(f: Forgejo, scope: string, id: i64) -> (err: string) {
	status: int
	status, err = fj_call(f, "DELETE", fmt.tprintf("%s/actions/runners/%d", scope, id), cast(^int)nil)
	if status == 404 {
		return "" // already gone (ephemeral runners are removed by Forgejo after their job)
	}
	return
}

fj_list_runners :: proc(f: Forgejo, scope: string) -> (runners: []Fj_Runner, err: string) {
	all := make([dynamic]Fj_Runner, 0, 16, context.temp_allocator)
	for page := 1; page <= 50; page += 1 {
		batch: []Fj_Runner
		if _, err = fj_call(f, "GET", fmt.tprintf("%s/actions/runners?page=%d&limit=50", scope, page), &batch); err != "" {
			return
		}
		append(&all, ..batch)
		if len(batch) < 50 {
			break
		}
	}
	return all[:], ""
}
