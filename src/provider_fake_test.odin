package orcjo

// A fake provider and a fake Forgejo, to run whole daemon ticks in unit tests. The fake provider
// is also the smallest complete example of a provider (see docs/providers.md).

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

fake_provider_type := Provider_Type {
	name            = "fake",
	template_syntax = "name",
	open            = proc(s: Provider_Section) -> (rawptr, string) {return new(Fake_Provider), ""},
	parse_template  = proc(s: string) -> (Template, bool) {return Template{id = s}, s != ""},
	list            = fake_list,
	new_id          = fake_new_id,
	create          = fake_create,
	start           = proc(p: ^Provider, node, id: string) -> string {return fake_set_status(p, id, "running")},
	stop            = proc(p: ^Provider, node, id: string) -> string {return fake_set_status(p, id, "stopped")},
	destroy         = fake_destroy,
	status          = fake_status,
	set_tags        = fake_set_tags,
	agent_ping      = proc(p: ^Provider, node, id: string) -> bool {st, err := fake_status(p, node, id); return err == "" && st.status == "running"},
	write_file      = fake_write_file,
}

Fake_Machine :: struct {
	id, template, tags, status: string, // heap
	files:                      map[string]string, // path -> content (heap)
}

Fake_Provider :: struct {
	mu:       sync.Mutex,
	next:     int,
	machines: [dynamic]Fake_Machine,
	creates:  int,
	fail_list, fail_create: bool,
}

@(private = "file")
fake_of :: proc(p: ^Provider) -> ^Fake_Provider {return (^Fake_Provider)(p.data)}

@(private = "file")
fake_find :: proc(f: ^Fake_Provider, id: string) -> int {
	for m, i in f.machines {
		if m.id == id {
			return i
		}
	}
	return -1
}

fake_list :: proc(p: ^Provider) -> ([]Machine, string) {
	f := fake_of(p)
	sync.guard(&f.mu)
	if f.fail_list {
		return nil, "fake: list failed"
	}
	out := make([]Machine, len(f.machines), context.temp_allocator)
	for m, i in f.machines {
		out[i] = Machine{id = strings.clone(m.id, context.temp_allocator), status = strings.clone(m.status, context.temp_allocator), tags = strings.clone(m.tags, context.temp_allocator), uptime = 1 if m.status == "running" else 0, template = has_template_tag(m.tags)}
	}
	return out, ""
}

fake_new_id :: proc(p: ^Provider, pool: string) -> (string, string) {
	f := fake_of(p)
	sync.guard(&f.mu)
	f.next += 1
	return fmt.tprintf("m%d", f.next), ""
}

fake_create :: proc(p: ^Provider, req: Create_Request) -> string {
	f := fake_of(p)
	sync.guard(&f.mu)
	if f.fail_create {
		return "fake: create failed"
	}
	f.creates += 1
	append(&f.machines, Fake_Machine{id = strings.clone(req.id), template = strings.clone(req.template.id), tags = strings.clone(req.tags), status = strings.clone("stopped")})
	return ""
}

fake_set_status :: proc(p: ^Provider, id, status: string) -> string {
	f := fake_of(p)
	sync.guard(&f.mu)
	i := fake_find(f, id)
	if i < 0 {
		return "fake: no such machine"
	}
	f.machines[i].status = strings.clone(status)
	return ""
}

fake_destroy :: proc(p: ^Provider, node, id: string) -> string {
	f := fake_of(p)
	sync.guard(&f.mu)
	i := fake_find(f, id)
	if i < 0 {
		return "fake: no such machine"
	}
	ordered_remove(&f.machines, i)
	return ""
}

fake_status :: proc(p: ^Provider, node, id: string) -> (Machine_Status, string) {
	f := fake_of(p)
	sync.guard(&f.mu)
	i := fake_find(f, id)
	if i < 0 {
		return {}, "fake: no such machine"
	}
	return Machine_Status{status = strings.clone(f.machines[i].status, context.temp_allocator)}, ""
}

fake_set_tags :: proc(p: ^Provider, node, id, tags, description: string) -> string {
	f := fake_of(p)
	sync.guard(&f.mu)
	i := fake_find(f, id)
	if i < 0 {
		return "fake: no such machine"
	}
	f.machines[i].tags = strings.clone(tags)
	return ""
}

fake_write_file :: proc(p: ^Provider, node, id, path, content: string) -> string {
	f := fake_of(p)
	sync.guard(&f.mu)
	i := fake_find(f, id)
	if i < 0 || f.machines[i].status != "running" {
		return "fake: not running"
	}
	if f.machines[i].files == nil {
		f.machines[i].files = make(map[string]string)
	}
	f.machines[i].files[strings.clone(path)] = strings.clone(content)
	return ""
}

// ---- fake Forgejo: waiting jobs and runners in the admin scope ----
// One per test (tests run in parallel), found by the host name of the request URL.

Fj_Fake :: struct {
	mu:      sync.Mutex,
	jobs:    [dynamic]Fj_Job,
	runners: [dynamic]Fj_Runner,
	next:    i64,
	deleted: [dynamic]i64,
	done:    map[i64]Fj_Job, // jobs by ID, as repos/quonic/trusted/actions/jobs/ID has them
}

@(private = "file")
fj_fakes_mu: sync.Mutex
@(private = "file")
fj_fakes: map[string]^Fj_Fake

@(private = "file")
fj_fake_reply :: proc(status: int, v: any) -> (Http_Response, string) {
	data, _ := json.marshal(v, allocator = context.temp_allocator)
	return Http_Response{status = status, body = data, sent = true}, ""
}

@(private = "file")
fj_fake_transport :: proc(req: Http_Request) -> (Http_Response, string) {
	_, _, rest := strings.partition(req.url, "://")
	host, _, _ := strings.partition(rest, "/")
	sync.mutex_lock(&fj_fakes_mu)
	fj_fake := fj_fakes[host]
	sync.mutex_unlock(&fj_fakes_mu)
	sync.guard(&fj_fake.mu)
	// Repository IDs: 5 is quonic/trusted, 6 is mallory/evil, others can't be looked up.
	if strings.has_suffix(req.url, "/repositories/5") {
		return {status = 200, sent = true, body = transmute([]u8)string(`{"full_name":"quonic/trusted"}`)}, ""
	}
	if strings.has_suffix(req.url, "/repositories/6") {
		return {status = 200, sent = true, body = transmute([]u8)string(`{"full_name":"mallory/evil"}`)}, ""
	}
	if _, sep, id := strings.partition(req.url, "/repos/quonic/trusted/actions/jobs/"); sep != "" {
		n, _ := strconv.parse_i64(id)
		if job, found := fj_fake.done[n]; found {
			return fj_fake_reply(200, job)
		}
		return {status = 404, sent = true}, ""
	}
	_, _, path := strings.partition(req.url, "/api/v1/admin/actions/runners")
	switch {
	case strings.has_prefix(path, "/jobs"):
		return fj_fake_reply(200, fj_fake.jobs[:])
	case path == "" && req.method == "POST":
		Req :: struct {
			name, description: string,
		}
		r: Req
		_ = json.unmarshal(req.body, &r, allocator = context.temp_allocator)
		fj_fake.next += 1
		append(&fj_fake.runners, Fj_Runner{id = fj_fake.next, name = strings.clone(r.name), description = strings.clone(r.description), status = "offline", ephemeral = true})
		return fj_fake_reply(201, Fj_New_Runner{id = fj_fake.next, uuid = fmt.tprintf("uuid-%d", fj_fake.next), token = fmt.tprintf("token-%d", fj_fake.next)})
	case strings.has_prefix(path, "?"):
		return fj_fake_reply(200, fj_fake.runners[:])
	case strings.has_prefix(path, "/"):
		id, _ := strconv.parse_i64(path[1:])
		for r, i in fj_fake.runners {
			if r.id == id {
				if req.method == "DELETE" {
					ordered_remove(&fj_fake.runners, i)
					append(&fj_fake.deleted, id)
					return {status = 204, sent = true}, ""
				}
				return fj_fake_reply(200, r)
			}
		}
		return {status = 404, sent = true}, ""
	}
	return {status = 404, sent = true}, ""
}

@(private = "file")
fake_daemon :: proc(host: string, warm: int) -> (d: ^Daemon, f: ^Fake_Provider, fj: ^Fj_Fake) {
	f = new(Fake_Provider)
	providers := make([]Provider, 1)
	providers[0] = Provider{name = "fk", type = &fake_provider_type, data = f}
	pools := make([]Pool, 1)
	labels := make([]string, 1)
	labels[0] = "linux"
	templates := make([]Template, 1)
	templates[0] = Template{id = "tpl"}
	pools[0] = Pool{name = "lin", provider = 0, labels = labels, os = .Linux, scope = "admin", templates = templates, max = 2, boot_timeout = 30, assign_timeout = 600, max_lifetime = 3600, warm = warm, warm_max_age = 3600}
	d = daemon_make(Config{forgejo_url = fmt.aprintf("https://%s/", host), providers = providers, pools = pools, warm = true}, false)
	d.fj.transport = fj_fake_transport
	fj = new(Fj_Fake)
	sync.mutex_lock(&fj_fakes_mu)
	fj_fakes[strings.clone(host)] = fj
	sync.mutex_unlock(&fj_fakes_mu)
	return
}

// add_provider gives the daemon a second provider, "fk2", with a pool "more" for the same label.
// It sorts after "lin", so it gets what "lin" can't take.
@(private = "file")
add_provider :: proc(d: ^Daemon, repos: []string) -> ^Fake_Provider {
	f := new(Fake_Provider)
	providers := make([]Provider, 2)
	providers[0] = d.cfg.providers[0]
	providers[1] = Provider{name = "fk2", type = &fake_provider_type, data = f}
	pools := make([]Pool, 2)
	pools[0] = d.cfg.pools[0]
	pools[1] = pools[0]
	pools[1].name = "more"
	pools[1].provider = 1
	pools[1].repos = repos
	d.cfg.providers = providers
	d.cfg.pools = pools
	d.provider_down = make([]bool, 2)
	d.provider_ok_at = make([]time.Time, 2)
	return f
}

@(private = "file")
wait_for_refills :: proc(d: ^Daemon) {
	for {
		sync.mutex_lock(&d.mu)
		n := 0
		for _, v in d.filling {
			n += v
		}
		sync.mutex_unlock(&d.mu)
		if n == 0 {
			return
		}
		time.sleep(10 * time.Millisecond)
	}
}

@(private = "file")
tick :: proc(d: ^Daemon) {
	run_tick(d)
	free_all(context.temp_allocator)
	wait_for_launches(d)
	wait_for_refills(d)
}

@(test)
test_daemon_cold_launch_and_reap :: proc(t: ^testing.T) {
	// Launch threads free what the main thread allocated: use the plain heap, not the tracker.
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("cold", 0)
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "ABC-1", runs_on = {"linux"}, status = "waiting", html_url = "https://git.example.com/r/actions/runs/1"})

	tick(d)
	testing.expect_value(t, len(f.machines), 1)
	testing.expect_value(t, len(fj_fake.runners), 1)
	m := f.machines[0]
	testing.expect_value(t, m.status, "running")
	testing.expect_value(t, m.template, "tpl")
	o, ok := parse_owned(Machine{id = m.id, tags = m.tags})
	testing.expect(t, ok && !o.warm && o.pool == "lin" && o.handle == "abc-1" && o.runner_id == 1 && o.job_id == 11 && o.repo_id == 5)
	testing.expect_value(t, m.files["/run/orcjo/token"], "token-1")
	testing.expect(t, strings.contains(m.files["/run/orcjo/job.json"], `"uuid":"uuid-1"`), m.files["/run/orcjo/job.json"])

	// The job is taken (no longer waiting), the runner works on it: nothing to do.
	clear(&fj_fake.jobs)
	fj_fake.runners[0].status = "active"
	tick(d)
	testing.expect_value(t, len(f.machines), 1)
	testing.expect_value(t, f.creates, 1)

	// The guest powers off after its job: the VM is destroyed and the runner deleted.
	f.machines[0].status = "stopped"
	tick(d)
	testing.expect_value(t, len(f.machines), 0)
	testing.expect_value(t, len(fj_fake.deleted), 1)
	testing.expect_value(t, len(d.launching), 0)
}

// Forgejo lists a job until it is over, so also while it runs. A machine past assign_timeout must
// outlive that, and only go if its job still waits.
@(test)
test_daemon_keeps_running_job :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("longjob", 0)
	d.cfg.pools[0].assign_timeout = 0 // the fake's machines are 1 second old
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "ABC-1", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, len(f.machines), 1)

	fj_fake.jobs[0].status = "running"
	for status in ([]string{"active", "offline", "active"}) {
		fj_fake.runners[0].status = status
		tick(d)
		testing.expectf(t, len(f.machines) == 1, "runner %s: the machine of a running job was destroyed", status)
		if len(f.machines) == 0 {
			return
		}
	}
	testing.expect_value(t, f.creates, 1)

	fj_fake.jobs[0].status = "waiting"
	run_tick(d)
	testing.expect_value(t, len(f.machines), 0)
	free_all(context.temp_allocator)
	wait_for_launches(d)
}

@(test)
test_daemon_warm_handout :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("warm", 1)

	tick(d) // no jobs: a warm VM is cloned and started
	testing.expect_value(t, len(f.machines), 1)
	o, ok := parse_owned(Machine{id = f.machines[0].id, tags = f.machines[0].tags})
	testing.expect(t, ok && o.warm && o.template == "tpl")
	testing.expect_value(t, f.machines[0].status, "running")
	testing.expect_value(t, len(d.filling_vms), 0)

	tick(d) // enough warm VMs: none added
	testing.expect_value(t, f.creates, 1)

	append(&fj_fake.jobs, Fj_Job{id = 12, repo_id = 5, handle = "w-1", runs_on = {"linux"}, status = "waiting"})
	tick(d) // the job takes the warm VM, and a new warm VM is cloned in the slot left free
	testing.expect_value(t, f.creates, 2)
	testing.expect_value(t, len(f.machines), 2)
	m := f.machines[0]
	o, ok = parse_owned(Machine{id = m.id, tags = m.tags})
	testing.expect(t, ok && !o.warm && o.handle == "w-1" && o.assigned != 0, m.tags)
	testing.expect_value(t, m.files["/run/orcjo/token"], "token-1")

	testing.expect(t, f.machines[1].tags == warm_tags("lin", "tpl"), f.machines[1].tags)

	clear(&fj_fake.jobs)
	fj_fake.runners[0].status = "active"
	tick(d) // pool full (max 2): a job VM and a warm VM
	testing.expect_value(t, f.creates, 2)
	testing.expect_value(t, len(f.machines), 2)
}

@(test)
test_daemon_provider_down :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("down", 0)
	append(&fj_fake.jobs, Fj_Job{id = 13, handle = "x-1", runs_on = {"linux"}, status = "waiting"})
	f.fail_list = true
	level := context.logger.lowest_level
	context.logger.lowest_level = .Fatal // the listing error is expected
	tick(d)
	context.logger.lowest_level = level
	testing.expect_value(t, f.creates, 0) // nothing is launched while machines can't be listed
	f.fail_list = false
	tick(d)
	testing.expect_value(t, f.creates, 1)
}

@(test)
test_daemon_overflow :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("overflow", 0) // pool lin: max 2
	f2 := add_provider(d, {"quonic/*"})
	for repo, i in ([]i64{5, 5, 6, 7, 5}) {
		append(&fj_fake.jobs, Fj_Job{id = i64(20 + i), repo_id = repo, handle = fmt.aprintf("o-%d", i), runs_on = {"linux"}, status = "waiting"})
	}
	tick(d)
	testing.expect_value(t, f.creates, 2) // lin is full
	testing.expect_value(t, f2.creates, 1) // only the trusted repository's job overflows
	o, ok := parse_owned(Machine{id = "x", tags = f2.machines[0].tags})
	testing.expect(t, ok && o.pool == "more" && o.handle == "o-4" && o.repo_id == 5, f2.machines[0].tags)
}

@(test)
test_daemon_overflow_provider_trouble :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("trouble", 0)
	f2 := add_provider(d, nil)
	// The first pool's provider can't be listed: the job goes to the second.
	f.fail_list = true
	level := context.logger.lowest_level
	context.logger.lowest_level = .Fatal
	append(&fj_fake.jobs, Fj_Job{id = 30, handle = "t-0", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	context.logger.lowest_level = level
	testing.expect_value(t, f.creates, 0)
	testing.expect_value(t, f2.creates, 1)

	// It lists again but can't create: its job is retried later, and other jobs avoid it.
	f.fail_list = false
	f.fail_create = true
	append(&fj_fake.jobs, Fj_Job{id = 31, handle = "t-1", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, f2.creates, 1)
	testing.expect(t, "t-1" in d.backoff)
	append(&fj_fake.jobs, Fj_Job{id = 32, handle = "t-2", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, f2.creates, 2)
	testing.expect_value(t, f.creates, 0)
}

// What the web interface shows, tick by tick.
@(test)
test_daemon_publishes_snapshots :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("snap", 0)
	d.shared = shared_make(d.cfg)
	job := Fj_Job{id = 11, repo_id = 5, name = "build", handle = "ABC-1", runs_on = {"linux"}, status = "waiting", html_url = "https://git.example.com/r/1"}
	append(&fj_fake.jobs, job)

	// The launch this tick starts is in this tick's snapshot (its machine is not listed yet).
	run_tick(d)
	s := d.shared.cur
	testing.expect(t, s.forgejo_checked && s.forgejo_err == "")
	testing.expect_value(t, len(s.jobs), 1)
	testing.expect_value(t, s.jobs[0].name, "build")
	testing.expect_value(t, s.pools[0].jobs, 0)
	wait_for_launches(d)

	// Delivered, but the runner has not taken the job: it has a machine, so it is not waiting.
	tick(d)
	s = d.shared.cur
	testing.expect_value(t, s.pools[0].jobs, 1)
	testing.expect_value(t, s.jobs[0].state, Job_State.Starting)
	testing.expect_value(t, len(s.machines), 1)
	testing.expect_value(t, s.machines[0].id, "m1")
	testing.expect_value(t, s.machines[0].state, Machine_State.Running)
	testing.expect_value(t, s.machines[0].job_id, 11)
	testing.expect_value(t, s.machines[0].repo, "quonic/trusted")
	testing.expect_value(t, s.providers[0].machines, 1)

	// The provider stops answering: say so, keep when it last did.
	ok_at := s.providers[0].ok_at
	f.fail_list = true
	{
		context.logger = log.nil_logger() // the test runner counts a logged error as a failure
		tick(d)
	}
	s = d.shared.cur
	testing.expect_value(t, s.providers[0].err, "fake: list failed")
	testing.expect_value(t, s.providers[0].ok_at, ok_at)
	testing.expect(t, !s.forgejo_checked && !s.pools[0].provider_ok)
	f.fail_list = false

	// The job is done and the machine off: the tick destroys it and no longer shows it.
	clear(&fj_fake.jobs)
	f.machines[0].status = "stopped"
	tick(d)
	s = d.shared.cur
	testing.expect_value(t, len(s.machines), 0)
	testing.expect_value(t, len(s.jobs), 0)

	// A failed launch: the job retries, and the pool is marked.
	f.fail_create = true
	job.id, job.handle = 12, "ABC-2"
	append(&fj_fake.jobs, job)
	tick(d)
	tick(d)
	s = d.shared.cur
	testing.expect_value(t, s.jobs[0].state, Job_State.Retrying)
	testing.expect(t, s.pools[0].failing)
}

// A pool paused in the web interface gets no jobs and keeps no warm machines.
@(test)
test_daemon_paused_pool :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("paused", 1)
	d.shared = shared_make(d.cfg)
	db, err := db_open(":memory:")
	testing.expect_value(t, err, "")
	defer db_close(&db)
	tick(d) // a warm machine
	testing.expect_value(t, len(f.machines), 1)

	testing.expect_value(t, pause_set(db, d.shared, "lin", "jo", true, 5), "")
	append(&fj_fake.jobs, Fj_Job{id = 1, repo_id = 5, handle = "p-1", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, len(f.machines), 0)
	testing.expect_value(t, f.creates, 1)
	testing.expect(t, d.shared.cur.jobs[0].paused && d.shared.cur.jobs[0].state == .Waiting)

	// With another pool for the label, the job goes there.
	f2 := add_provider(d, nil)
	d.cfg.pools[1].warm = 0
	tick(d)
	testing.expect_value(t, f.creates, 1)
	testing.expect_value(t, f2.creates, 1)

	testing.expect_value(t, pause_set(db, d.shared, "lin", "jo", false, 6), "")
	tick(d)
	testing.expect_value(t, f.creates, 2) // warm again
	testing.expect_value(t, len(d.shared.paused), 0)

	// Pauses outlive a restart, but not their pool.
	pause_set(db, d.shared, "lin", "jo", true, 7)
	pause_set(db, d.shared, "lin", "al", true, 8) // already paused
	pause_set(db, d.shared, "more", "jo", true, 7)
	again := shared_make(d.cfg)
	{
		context.logger = log.nil_logger()
		testing.expect_value(t, pauses_load(db, again, d.cfg.pools[:1]), "")
	}
	testing.expect(t, len(again.paused) == 1 && again.paused["lin"] == Pause{user = "jo", at = 7})
	n, _ := db_int(db, "SELECT count(*) FROM paused_pools")
	testing.expect_value(t, n, 1)
}

// Machines removed in the web interface.
@(test)
test_daemon_removes_machines_on_request :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("remove", 0)
	d.shared = shared_make(d.cfg)
	append(&fj_fake.jobs, Fj_Job{id = 1, repo_id = 5, handle = "r-1", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	clear(&fj_fake.jobs)
	fj_fake.runners[0].status = "active"
	tick(d)
	m := d.shared.cur.machines[0]
	testing.expect(t, m.state == .Running && m.handle == "r-1" && !m.waiting)

	// The id belongs to another machine than the one meant: leave it.
	removal_ask(d.shared, "fk/m1", "r-0", "jo")
	removal_ask(d.shared, "fk/m9", "r-1", "jo")
	tick(d)
	testing.expect(t, len(f.machines) == 1 && len(d.shared.removals) == 0)

	// The provider does not answer: the removal waits for it.
	removal_ask(d.shared, "fk/m1", "r-1", "jo")
	removal_ask(d.shared, "fk/m1", "r-1", "jo") // twice is once
	f.fail_list = true
	{
		context.logger = log.nil_logger()
		tick(d)
	}
	testing.expect(t, len(f.machines) == 1 && len(d.shared.removals) == 1)
	f.fail_list = false
	tick(d)
	testing.expect(t, len(f.machines) == 0 && len(d.shared.removals) == 0 && len(d.shared.cur.machines) == 0)
	testing.expect(t, len(fj_fake.deleted) == 1, "its runner goes too")

	// A warm machine is replaced.
	d.cfg.pools[0].warm = 1
	tick(d)
	id := strings.clone(f.machines[0].id)
	removal_ask(d.shared, fmt.tprintf("fk/%s", id), "", "jo")
	tick(d)
	testing.expect(t, len(f.machines) == 1 && f.machines[0].id != id)
	testing.expect_value(t, len(d.shared.removals), 0)
}

// A restart asked for in the web interface waits for launches, and starts none.
@(test)
test_daemon_restart_waits_for_launches :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj := fake_daemon("restart.test", 1)
	d.shared = shared_make(d.cfg)
	append(&fj.jobs, Fj_Job{id = 1, handle = "h1", name = "j", runs_on = []string{"linux"}, repo_id = 5, status = "waiting"})
	testing.expect(t, !restart_due(d))
	sync.mutex_lock(&d.mu)
	d.filling["lin"] = 1
	sync.mutex_unlock(&d.mu)
	d.shared.restart_at = time.now()
	testing.expect(t, !restart_due(d), "the browser needs its answer first")
	d.shared.restart_at = time.time_add(time.now(), -2 * time.Second)
	testing.expect(t, !restart_due(d), "a machine is being made")
	sync.mutex_lock(&d.mu)
	d.filling["lin"] = 0
	sync.mutex_unlock(&d.mu)
	testing.expect(t, restart_due(d))
	tick(d)
	testing.expect_value(t, f.creates, 0)
	d.shared.restart_at = {}
	tick(d)
	testing.expect(t, f.creates > 0)
}

@(test)
test_daemon_snapshot_of_warm_machines :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, _, fj_fake := fake_daemon("snapwarm", 1)
	d.shared = shared_make(d.cfg)
	tick(d)
	tick(d)
	s := d.shared.cur
	testing.expect_value(t, s.pools[0].warm, 1)
	testing.expect_value(t, s.pools[0].warm_want, 1)
	testing.expect_value(t, s.machines[0].state, Machine_State.Warm)

	// A job takes it: one machine, one slot, never counted twice.
	append(&fj_fake.jobs, Fj_Job{id = 13, repo_id = 5, handle = "W-1", runs_on = {"linux"}, status = "waiting"})
	run_tick(d)
	s = d.shared.cur
	n := 0
	for m in s.machines {
		n += int(m.id == "m1")
	}
	testing.expect_value(t, n, 1)
	wait_for_launches(d)
	wait_for_refills(d)
	tick(d)
	s = d.shared.cur
	testing.expect_value(t, s.pools[0].jobs, 1)
}

// A pool that names a definition clones from the newest template built for it, and its warm
// machines follow a new build.
@(test)
test_daemon_named_templates :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("named", 0)
	d.shared = shared_make(d.cfg)
	named := make([]Template_Ref, 1)
	named[0] = Template_Ref{name = "lin"}
	d.cfg.pools[0].templates = nil
	d.cfg.pools[0].named = named
	template :: proc(f: ^Fake_Provider, id: string, built: i64) {
		sync.guard(&f.mu)
		append(&f.machines, Fake_Machine{id = strings.clone(id), tags = template_tags("lin", built, context.allocator), status = strings.clone("stopped")})
	}
	machine :: proc(f: ^Fake_Provider, template: string) -> (m: Fake_Machine, ok: bool) {
		sync.guard(&f.mu)
		for fm in f.machines {
			if fm.template == template {
				return fm, true
			}
		}
		return
	}
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "N-1", runs_on = {"linux"}, status = "waiting"})

	// Nothing is built for it: no machine, and the pages say why.
	{
		context.logger = log.nil_logger() // "no online node with a template"
		tick(d)
	}
	testing.expect_value(t, f.creates, 0)
	testing.expect(t, d.shared.cur.pools[0].no_template)
	testing.expect_value(t, d.shared.cur.pools[0].definitions[0], "@lin")

	// A template appears: the job gets a machine from it, and says so in its tags.
	template(f, "tpl-a", 100)
	tick(d)
	m, found := machine(f, "tpl-a")
	testing.expect(t, found)
	o, ok := parse_owned(Machine{id = m.id, tags = m.tags})
	testing.expect(t, ok && o.template == "tpl-a" && o.handle == "n-1", m.tags)
	tick(d) // the machine is in the next tick's list
	s := d.shared.cur
	testing.expect(t, !s.pools[0].no_template)
	testing.expect_value(t, len(s.templates), 1)
	testing.expect(t, s.templates[0].id == "tpl-a" && s.templates[0].definition == "lin" && s.templates[0].built == 100 && s.templates[0].state == .Used)
	testing.expect_value(t, s.templates[0].pools[0], "lin")
	testing.expect_value(t, s.templates[0].machines, 1)

	// A newer build: the next job is made from that one. The machine at work stays.
	template(f, "tpl-b", 200)
	fj_fake.jobs[0].status = "running"
	fj_fake.runners[0].status = "active"
	append(&fj_fake.jobs, Fj_Job{id = 12, repo_id = 5, handle = "N-2", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	_, found = machine(f, "tpl-b")
	testing.expect(t, found)
	_, found = machine(f, "tpl-a")
	testing.expect(t, found)
	tick(d)
	s = d.shared.cur
	testing.expect_value(t, len(s.templates), 2)
	testing.expect(t, s.templates[0].id == "tpl-b" && s.templates[0].state == .Used && s.templates[0].machines == 1)
	testing.expect(t, s.templates[1].id == "tpl-a" && s.templates[1].state == .Replaced && s.templates[1].machines == 1 && len(s.templates[1].pools) == 0)
}

@(test)
test_daemon_warm_follows_new_template :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, _ := fake_daemon("warmnamed", 1)
	named := make([]Template_Ref, 1)
	named[0] = Template_Ref{name = "lin"}
	d.cfg.pools[0].templates = nil
	d.cfg.pools[0].named = named
	append(&f.machines, Fake_Machine{id = strings.clone("tpl-a"), tags = template_tags("lin", 100, context.allocator), status = strings.clone("stopped")})
	tick(d)
	tick(d)
	testing.expect_value(t, len(f.machines), 2)
	testing.expect_value(t, f.machines[1].template, "tpl-a")

	// A newer build: the warm machine of the old one goes, and one of the new one comes.
	append(&f.machines, Fake_Machine{id = strings.clone("tpl-b"), tags = template_tags("lin", 200, context.allocator), status = strings.clone("stopped")})
	tick(d)
	tick(d)
	testing.expect_value(t, len(f.machines), 3)
	testing.expect_value(t, f.machines[2].template, "tpl-b")
	o, ok := parse_owned(Machine{id = f.machines[2].id, tags = f.machines[2].tags})
	testing.expect(t, ok && o.warm && o.template == "tpl-b")
}

// The history and the counters, tick by tick.
@(test)
test_daemon_writes_history :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	d, f, fj_fake := fake_daemon("history", 0)
	d.cfg.web.data_dir = dir
	d.cfg.web.history_days = 90
	err: string
	d.history, err = history_open(d.cfg)
	testing.expect_value(t, err, "")
	defer history_close(d.history)
	db := d.history.db
	row :: proc(t: ^testing.T, db: Db, handle: string, loc := #caller_location) -> (launches, delivered, ended, started: i64, reason, result, name: string) {
		rows, err := db_query(db, "SELECT launches, delivered, ended, started, end_reason, result, name FROM jobs WHERE handle = ?", handle)
		testing.expect_value(t, err, "", loc = loc)
		defer db_done(&rows)
		found, _ := db_next(&rows)
		testing.expectf(t, found, "no row for %s", handle, loc = loc)
		return db_col_int(rows, 0), db_col_int(rows, 1), db_col_int(rows, 2), db_col_int(rows, 3), db_col_text(rows, 4), db_col_text(rows, 5), db_col_text(rows, 6)
	}

	// The first launch fails. The job is not called over while it waits for the next one.
	job := Fj_Job{id = 11, repo_id = 5, name = "build <x>", handle = "ABC-1", runs_on = {"linux"}, status = "waiting", html_url = "https://git.example.com/r/1"}
	append(&fj_fake.jobs, job)
	f.fail_create = true
	{
		context.logger = log.nil_logger()
		tick(d)
	}
	f.fail_create = false
	tick(d)
	launches, delivered, ended, started, reason, result, name := row(t, db, "abc-1")
	testing.expect(t, launches == 1 && delivered == 0 && ended == 0 && result == "" && name == "build <x>")
	n: i64
	n, err = db_int(db, "SELECT count(*) FROM failures WHERE handle = 'abc-1' AND stage = 'clone' AND error LIKE '%create failed%'")
	testing.expect_value(t, n, 1)

	// The second one delivers the job.
	key_drop(&d.backoff, "abc-1")
	tick(d)
	tick(d)
	launches, delivered, ended, started, reason, result, name = row(t, db, "abc-1")
	testing.expect(t, launches == 2 && delivered != 0 && ended == 0)

	// The machine is done, but Forgejo does not call the job over yet: ask again later.
	clear(&fj_fake.jobs)
	f.machines[0].status = "stopped"
	job.status = "running"
	fj_fake.done[11] = job
	tick(d)
	launches, delivered, ended, started, reason, result, name = row(t, db, "abc-1")
	testing.expect(t, ended != 0 && result == "" && reason == "finished (powered off)", reason)
	job.status = "success"
	job.steps = {{"2026-12-16T20:37:57-06:00", "2026-12-16T20:37:56-06:00"}, {"2026-12-16T20:37:56-06:00", "2026-12-16T20:38:58-06:00"}, {"1970-01-01T00:00:00Z", ""}}
	fj_fake.done[11] = job
	tick(d)
	_, _, _, _, _, result, _ = row(t, db, "abc-1")
	testing.expect_value(t, result, "") // too soon to ask again
	_, err = db_run(db, "UPDATE jobs SET checked = 1")
	tick(d)
	_, _, _, started, _, result, _ = row(t, db, "abc-1")
	testing.expect_value(t, result, "success")
	testing.expect_value(t, started, 1797475076)
	repo := ""
	{
		rows, qerr := db_query(db, "SELECT name FROM repos WHERE id = 5")
		testing.expect_value(t, qerr, "")
		db_next(&rows)
		repo = db_col_text(rows, 0)
		db_done(&rows)
	}
	testing.expect_value(t, repo, "quonic/trusted")

	// A machine from before there was a history, and a job whose machine went unseen.
	f.next += 1
	append(&f.machines, Fake_Machine{id = "m9", status = strings.clone("stopped"), tags = vm_tags("lin", "old-1", 0, 12, 5, "tpl", 0, context.allocator)})
	_, err = db_run(db, "INSERT INTO jobs (handle, job_id, repo_id, pool, provider, warm, seen, launched, delivered) VALUES ('gone-1', 13, 5, 'lin', 'fk', 0, 100, 100, 101)")
	testing.expect_value(t, err, "")
	tick(d)
	_, _, ended, _, reason, _, _ = row(t, db, "old-1")
	testing.expect(t, ended != 0, reason)
	_, _, ended, _, reason, _, _ = row(t, db, "gone-1")
	testing.expect(t, ended != 0 && strings.contains(reason, "already gone"), reason)

	// The counters agree.
	b := strings.builder_make(context.temp_allocator)
	write_counters(&b, &d.history.metrics)
	text := strings.to_string(b)
	for want in ([]string {
		"# TYPE orcjo_launches_total counter\norcjo_launches_total{pool=\"lin\"} 2\n",
		`orcjo_launch_failures_total{pool="lin",stage="clone"} 1`,
		`orcjo_launch_failures_total{pool="lin",stage="job.json"} 0`,
		`orcjo_machines_removed_total{pool="lin",reason="finished"} 2`,
		`orcjo_jobs_total{pool="lin",result="success"} 1`,
		`orcjo_launch_seconds_bucket{pool="lin",warm="false",le="2.5"} 1`,
		`orcjo_launch_seconds_bucket{pool="lin",warm="false",le="+Inf"} 1`,
		`orcjo_launch_seconds_count{pool="lin",warm="true"} 0`,
		`orcjo_queue_seconds_count{pool="lin"} 2`,
	}) {
		testing.expectf(t, strings.contains(text, want), "%q is not in:\n%s", want, text)
	}

	// Old jobs go, with the repositories that only they had.
	testing.expect_value(t, history_prune(db, time.time_to_unix(time.now()) + 10), "")
	n, err = db_int(db, "SELECT (SELECT count(*) FROM jobs) + (SELECT count(*) FROM failures) + (SELECT count(*) FROM repos)")
	testing.expect_value(t, n, 0)
}
