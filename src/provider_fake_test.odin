package orcjo

// A fake provider and a fake Forgejo, to run whole daemon ticks in unit tests. The fake provider
// is also the smallest complete example of a provider (see docs/providers.md).

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:slice"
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
	memory_each     = proc(p: ^Provider) -> i64 {return fake_of(p).mem},
	new_id          = fake_new_id,
	create          = fake_create,
	start           = proc(p: ^Provider, node, id: string) -> string {return "fake: start failed" if fake_of(p).fail_start else fake_set_status(p, id, "running")},
	stop            = proc(p: ^Provider, node, id: string) -> string {return "fake: stop failed" if fake_of(p).fail_stop else fake_set_status(p, id, "stopped")},
	destroy         = fake_destroy,
	status          = fake_status,
	set_tags        = fake_set_tags,
	agent_ping      = proc(p: ^Provider, node, id: string) -> bool {st, err := fake_status(p, node, id); return err == "" && st.status == "running" && !fake_of(p).mute},
	write_file      = fake_write_file,
	has_address     = proc(p: ^Provider, node, id: string) -> (bool, string) {f := fake_of(p); return !f.no_address, f.address_err},
	logs            = fake_logs,
	build           = fake_build,
	mark_template   = proc(p: ^Provider, node, id, tags: string, rejected: bool) -> string {return fake_set_tags(p, node, id, tags, "")},
	remove_template = proc(p: ^Provider, node, id: string) -> string {
		f := (^Fake_Provider)(p.data)
		sync.mutex_lock(&f.mu)
		f.removes += 1
		fail := f.fail_remove
		sync.mutex_unlock(&f.mu)
		return "fake: the template is in use" if fail else fake_destroy(p, node, id)
	},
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
	fail_list, fail_create, fail_start: bool,
	builds:     int,
	fail_build: bool,
	hold_build: bool, // a build waits while this is set (atomic)
	fail_remove: bool,
	mute:        bool, // no guest agent answers
	uptime:      i64, // of the machines that run; 0 = 1 s
	no_address:  bool, // no machine gets a network address
	address_err: string, // it can't be known
	fail_write:  string, // the path of a file that can't be written
	last_words:  string, // what every machine wrote
	fail_tags:   bool,
	fail_destroy: bool,
	fail_stop:   bool,
	logs_err:    string,
	old_tags:    string, // of the first machine, if the list lags behind
	hold_logs:   bool, // reading that waits while this is set (atomic)
	logs_read:   int,
	removes:    int, // tries to remove a template
	end_build_in_list: bool, // the next list lets the build go and waits for its end, after it has read the machines
	list_lags:  string, // a machine of which the list does not say yet that it is a template, as Proxmox's right after a build
	built:      int, // builds that ended
	mem:        i64, // bytes a machine has, unless mem_of has its template
	mem_of:     map[string]i64, // template -> bytes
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
		out[i] = Machine{id = strings.clone(m.id, context.temp_allocator), status = strings.clone(m.status, context.temp_allocator), tags = strings.clone(f.old_tags if i == 0 && f.old_tags != "" else m.tags, context.temp_allocator), uptime = max(f.uptime, 1) if m.status == "running" else 0, template = has_template_tag(m.tags) && m.id != f.list_lags}
		out[i].mem = f.mem_of[m.template] if m.template in f.mem_of else f.mem_of[m.id]
	}
	if f.end_build_in_list {
		// The list is a moment old by the time the tick uses it: the build ends in between.
		f.end_build_in_list = false
		built := f.built
		sync.atomic_store(&f.hold_build, false)
		for f.built == built {
			sync.mutex_unlock(&f.mu)
			time.sleep(time.Millisecond)
			sync.mutex_lock(&f.mu)
		}
		sync.mutex_unlock(&f.mu)
		time.sleep(20 * time.Millisecond) // the build's thread ends
		sync.mutex_lock(&f.mu)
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
	if i < 0 || f.fail_destroy {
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
	if i < 0 || f.fail_tags {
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
	if path == f.fail_write {
		return "fake: can't write"
	}
	if f.machines[i].files == nil {
		f.machines[i].files = make(map[string]string)
	}
	f.machines[i].files[strings.clone(path)] = strings.clone(content)
	return ""
}

fake_logs :: proc(p: ^Provider, node, id: string, kind: Os_Kind) -> (string, string) {
	f := fake_of(p)
	for sync.atomic_load(&f.hold_logs) {
		time.sleep(time.Millisecond)
	}
	sync.guard(&f.mu)
	f.logs_read += 1
	if fake_find(f, id) < 0 {
		return "", "fake: no such machine" // too late
	}
	return strings.clone(f.last_words, context.temp_allocator), "" if f.last_words != "" else f.logs_err if f.logs_err != "" else "fake: no answer"
}

// fake_build makes a machine with the build's tags, and a template of it when the test lets it.
fake_build :: proc(p: ^Provider, b: ^Build) -> (id: string, err: string) {
	f := fake_of(p)
	sync.mutex_lock(&f.mu)
	f.next += 1
	id = fmt.tprintf("t%d", f.next)
	fail := f.fail_build
	sync.mutex_unlock(&f.mu)
	build_machine(b, id)
	sync.mutex_lock(&f.mu)
	append(&f.machines, Fake_Machine{id = strings.clone(id), tags = strings.clone(build_tags(b.def.name)), status = strings.clone("running")})
	f.builds += 1 // with its machine, so that a test that waits for the one finds the other
	sync.mutex_unlock(&f.mu)
	build_log(b, "fake build of %s", b.def.name)
	build_output(b, "output <b>\n")
	for sync.atomic_load(&f.hold_build) {
		if !build_wait(b, 2 * time.Millisecond) {
			fake_destroy(p, "", id)
			return "", BUILD_STOPPED
		}
	}
	if fail {
		fake_destroy(p, "", id)
		return "", "fake: build failed"
	}
	fake_set_status(p, id, "stopped")
	if err = build_trial(p, b, id); err != "" {
		fake_destroy(p, "", id)
		return "", err
	}
	fake_set_tags(p, "", id, template_tags(b.def.name, time.time_to_unix(time.now())), "")
	sync.mutex_lock(&f.mu)
	f.built += 1
	sync.mutex_unlock(&f.mu)
	return id, ""
}

// ---- fake Forgejo: waiting jobs and runners in the admin scope ----
// One per test (tests run in parallel), found by the host name of the request URL.

Fj_Fake :: struct {
	mu:      sync.Mutex,
	jobs:    [dynamic]Fj_Job,
	runners: [dynamic]Fj_Runner,
	next:    i64,
	deleted: [dynamic]i64,
	down:    bool, // it answers HTTP 503
	run:     Fj_Run, // every run of quonic/trusted
	cache:   int, // how the cache server at http://cache.HOST answers; 0: not at all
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
	host, _, _ := strings.partition(strings.trim_prefix(rest, "cache."), "/")
	sync.mutex_lock(&fj_fakes_mu)
	fj_fake := fj_fakes[host]
	sync.mutex_unlock(&fj_fakes_mu)
	sync.guard(&fj_fake.mu)
	if strings.has_prefix(req.url, "http://cache.") {
		return {status = fj_fake.cache, sent = true}, "" if fj_fake.cache != 0 else "cache: Connection refused"
	}
	if fj_fake.down {
		return {status = 503, sent = true}, ""
	}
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
	if strings.contains(req.url, "/repos/quonic/trusted/actions/runs/") {
		return fj_fake_reply(200, fj_fake.run)
	}
	_, _, path := strings.partition(req.url, "/api/v1/admin/actions/runners")
	switch {
	case path == "/jobs": // without ?labels=..., which would hide the jobs no pool can run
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

// said checks the messages OrcJo made since the last call, and that nothing in them is secret.
@(private = "file")
said :: proc(t: ^testing.T, d: ^Daemon, want: string, loc := #caller_location) {
	out := strings.builder_make(context.temp_allocator)
	for m in d.notifier.queue {
		for bad in ([]string{"fake:", "quonic", "mallory", "secret job"}) {
			testing.expectf(t, !strings.contains(m.title, bad) && !strings.contains(m.text, bad), "%q in %v", bad, m, loc = loc)
		}
		fmt.sbprintf(&out, "%s%s. ", "over: " if m.over else "", m.title)
	}
	clear(&d.notifier.queue)
	testing.expect_value(t, strings.to_string(out), want, loc = loc)
}

@(private = "file")
quiet_tick :: proc(d: ^Daemon) { // the test runner counts a logged error as a failure
	context.logger = log.nil_logger()
	tick(d)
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

// Forgejo deletes the runner as soon as its job ends. The machine then gets time to power off, also
// past assign_timeout. If it hangs in its shutdown, the job's result says whether it ended well.
@(test)
test_daemon_lets_finished_machine_power_off :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	How :: enum {
		Powers_Off,
		Hangs,
		Hangs_Result_Unknown,
	}
	want := [How]End_Kind{.Powers_Off = .Finished, .Hangs = .Finished, .Hangs_Result_Unknown = .Runner_Gone}
	for how in How {
		d, f, fj_fake := fake_daemon(fmt.tprintf("poweroff%d", int(how)), 0)
		d.cfg.pools[0].assign_timeout = 0 // the fake's machines are 1 second old
		d.history = new(History)
		d.history.metrics = metrics_make(d.cfg.pools)
		d.history.batch = new(Event_Batch)
		db, err := db_open(":memory:")
		testing.expect_value(t, err, "")
		d.history.db = db
		if how != .Hangs_Result_Unknown {
			fj_fake.done[11] = Fj_Job{id = 11, status = "success"}
		}
		append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "ABC-1", runs_on = {"linux"}, status = "waiting"})
		tick(d)
		clear(&fj_fake.jobs)
		runner := pop(&fj_fake.runners)
		tick(d)
		tick(d)
		testing.expect_value(t, len(f.machines), 1)
		testing.expect_value(t, len(d.gone_since), 1)

		// Forgejo has it after all: the grace starts over if it goes again.
		append(&fj_fake.runners, runner)
		fj_fake.runners[0].status = "active"
		tick(d)
		testing.expect_value(t, len(d.gone_since), 0)
		clear(&fj_fake.runners)
		tick(d)
		testing.expect_value(t, len(f.machines), 1)

		if how == .Powers_Off {
			f.machines[0].status = "stopped"
		} else {
			for _, &since in d.gone_since {
				since = time.time_add(since, -GONE_GRACE)
			}
		}
		tick(d)
		testing.expect_value(t, len(f.machines), 0)
		testing.expect_value(t, len(d.gone_since), 0)
		testing.expectf(t, d.history.metrics.pools[0].removed[want[how]] == 1, "%v: removed %v", how, d.history.metrics.pools[0].removed)
	}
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
	testing.expect(t, strings.contains(s.jobs[0].why, "fake: create failed"), s.jobs[0].why)
	testing.expect(t, s.pools[0].failing)
}

// Why each job waits, for the Overview page.
@(test)
test_daemon_says_why_jobs_wait :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("why", 0) // pool lin: max 2
	d.shared = shared_make(d.cfg)
	repos := []string{"quonic/*"}
	f2 := add_provider(d, repos) // pool more
	append(&fj_fake.jobs, Fj_Job{id = 1, repo_id = 5, handle = "w-1", runs_on = {"linux"}, status = "waiting"})
	append(&fj_fake.jobs, Fj_Job{id = 2, repo_id = 5, handle = "w-2", runs_on = {"linux"}, status = "waiting"})
	append(&fj_fake.jobs, Fj_Job{id = 3, repo_id = 6, handle = "w-3", runs_on = {"linux"}, status = "waiting"})
	append(&fj_fake.jobs, Fj_Job{id = 4, repo_id = 5, handle = "w-4", runs_on = {"linux", "gpu", "<b>"}, status = "waiting"})
	says :: proc(t: ^testing.T, d: ^Daemon, id: i64, state: Job_State, want: string, loc := #caller_location) {
		for j in d.shared.cur.jobs {
			if j.id == id {
				testing.expectf(t, j.state == state && j.why == want, "job %d: want %v %q, got %v %q", id, state, want, j.state, j.why, loc = loc)
				return
			}
		}
		testing.expectf(t, false, "job %d is not there", id, loc = loc)
	}
	tick(d)
	tick(d) // now the machines of the first tick are listed
	testing.expect(t, f.creates == 2 && f2.creates == 0)
	says(t, d, 1, .Starting, "")
	says(t, d, 3, .Waiting, "lin: all 2 machines are in use; more: the pool does not take jobs of mallory/evil")
	says(t, d, 4, .Unserved, "no pool for it has the labels gpu, <b>")
	page := render_overview(d.shared, time.now())
	testing.expect(t, strings.contains(page, "no pool for it has the labels gpu, &lt;b&gt;."), page)
	testing.expect(t, strings.contains(page, "Jobs waiting</dt><dd>1"), page)

	b := strings.builder_make(context.temp_allocator)
	write_gauges(&b, d.shared)
	testing.expect(t, strings.contains(strings.to_string(b), "orcjo_jobs_waiting{state=\"waiting\"} 1\n") && strings.contains(strings.to_string(b), "orcjo_jobs_waiting{state=\"unserved\"} 1\n"), strings.to_string(b))

	// A job of a repository that can't be looked up.
	append(&fj_fake.jobs, Fj_Job{id = 5, repo_id = 99, handle = "w-5", runs_on = {"linux"}, status = "waiting"})
	level := context.logger.lowest_level
	context.logger.lowest_level = .Error
	tick(d)
	context.logger.lowest_level = level
	says(t, d, 5, .Waiting, "lin: all 2 machines are in use; more: the job's repository could not be looked up")
	pop(&fj_fake.jobs)

	// The second pool is full too: a job it would never take must not hear that it only has to wait.
	append(&fj_fake.jobs, Fj_Job{id = 6, repo_id = 5, handle = "w-6", runs_on = {"linux"}, status = "waiting"})
	d.cfg.pools[1].max = 1
	for _ in 0 ..< 8 {
		tick(d) // the names of the repositories are looked up one by one
	}
	says(t, d, 3, .Waiting, "lin: all 2 machines are in use; more: the pool does not take jobs of mallory/evil")

	f.fail_list = true
	d.shared.paused["more"] = Pause{user = "jo"}
	{
		context.logger = log.nil_logger()
		tick(d)
	}
	says(t, d, 3, .Waiting, "lin: provider fk does not answer; more: the pool is paused")
}

// What the notifier is told, tick by tick, and what the messages must not have in them.
@(test)
test_daemon_notifies :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("notify", 0)
	d.notifier = notifier_make({url = "https://hook.example.com/", delay = 0, job_waits = 60}) // no thread: the messages stay in the queue
	tick(d)
	said(t, d, "")
	f.fail_list = true
	quiet_tick(d)
	quiet_tick(d)
	said(t, d, "Provider fk does not answer. ")
	f.fail_list = false
	tick(d)
	said(t, d, "over: Provider fk answers again. ")

	// Three launches in a row fail; then one works.
	f.fail_create = true
	append(&fj_fake.jobs, Fj_Job{id = 1, repo_id = 5, name = "secret job", handle = "n-1", runs_on = {"linux"}, status = "waiting"})
	for i in 1 ..= 4 {
		quiet_tick(d)
		key_drop(&d.backoff, "n-1")
		testing.expect_value(t, d.pool_failures["lin"], i)
	}
	said(t, d, "Launches in pool lin keep failing. ")
	f.fail_create = false
	tick(d)
	tick(d)
	said(t, d, "over: Launches in pool lin work again. ")

	// Forgejo is away. While no provider answers OrcJo does not ask it: that changes nothing.
	fj_fake.down = true
	quiet_tick(d)
	said(t, d, "Forgejo does not answer. ")
	fj_fake.down = false
	f.fail_list = true
	quiet_tick(d)
	said(t, d, "Provider fk does not answer. ")
	f.fail_list = false
	tick(d)
	said(t, d, "over: Forgejo answers again. over: Provider fk answers again. ")

	// No template.
	templates := d.cfg.pools[0].templates
	d.cfg.pools[0].templates = nil
	quiet_tick(d)
	said(t, d, "Pool lin has no template. ")
	f.fail_list = true
	quiet_tick(d) // it can't tell now
	f.fail_list = false
	d.cfg.pools[0].templates = templates
	tick(d)
	said(t, d, "Provider fk does not answer. over: Provider fk answers again. over: Pool lin has a template again. ")

	// Jobs that wait too long. The one with a machine on its way is not one of them.
	d.cfg.pools[0].max = 1
	append(&fj_fake.jobs, Fj_Job{id = 2, repo_id = 6, name = "secret job", handle = "n-2", runs_on = {"linux"}, status = "waiting"})
	append(&fj_fake.jobs, Fj_Job{id = 3, repo_id = 6, name = "secret job", handle = "n-3", runs_on = {"gpu"}, status = "waiting"})
	tick(d)
	said(t, d, "")
	for _, &since in d.first_seen {
		since = time.time_add(since, -time.Minute)
	}
	tick(d)
	said(t, d, "Jobs wait for more than 1 min. Jobs that no pool can run wait for more than 1 min. ")
	clear(&fj_fake.jobs)
	tick(d)
	said(t, d, "over: No job without a pool waits for more than 1 min any more. over: No job waits for more than 1 min any more. ")
}

// What OrcJo counts as a failed launch, for the notifier.
@(test)
test_daemon_counts_failures :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("notifywarm", 1)
	d.shared = shared_make(d.cfg)
	d.notifier = notifier_make({url = "https://hook.example.com/", delay = 3600})

	// Warm machines that start, but whose agent never answers: that the clone works says nothing.
	f.mute = true
	tick(d)
	f.uptime = 1000
	for i in 1 ..= 3 {
		testing.expect_value(t, d.pool_failures["lin"], i - 1)
		tick(d)
	}
	testing.expect_value(t, d.pool_failures["lin"], 3)
	said(t, d, "") // it must last

	// It has lasted, but nothing tries while the pool is paused.
	problem := &d.notifier.problems["launch/lin"]
	problem.there = time.Hour
	d.shared.paused["lin"] = Pause{user = "jo", at = 5}
	tick(d)
	tick(d)
	said(t, d, "")
	testing.expect_value(t, d.pool_failures["lin"], 4) // with the one that was there at the pause
	delete_key(&d.shared.paused, "lin")
	tick(d)
	said(t, d, "Launches in pool lin keep failing. ")
	testing.expect_value(t, d.pool_failures["lin"], 4) // the new one is not yet known

	// Its agent answers.
	f.mute = false
	d.notifier.cfg.delay = 0
	tick(d)
	testing.expect_value(t, d.pool_failures["lin"], 0)
	said(t, d, "over: Launches in pool lin work again. ")

	// A warm machine that takes a job and then fails is a failure. One that was off is not.
	f.fail_write = "/run/orcjo/job.json"
	append(&fj_fake.jobs, Fj_Job{id = 1, repo_id = 5, handle = "c-1", runs_on = {"linux"}, status = "waiting"})
	quiet_tick(d)
	testing.expect_value(t, d.pool_failures["lin"], 1)
	f.fail_write = ""
	quiet_tick(d) // the job is tried again
	testing.expect_value(t, d.pool_failures["lin"], 0)

	// A refill that can't make a machine counts too.
	clear(&d.warm_backoff)
	clear(&fj_fake.jobs)
	d.cfg.pools[0].max = 9
	d.cfg.pools[0].warm = 3
	f.fail_create = true
	quiet_tick(d)
	testing.expect(t, d.pool_failures["lin"] > 0)
}

// A machine without a network address gets no job, and the launch says what is wrong.
@(test)
test_daemon_no_address :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("noaddress", 0)
	d.address_wait = 0
	append(&fj_fake.jobs, Fj_Job{id = 1, repo_id = 5, handle = "a-1", runs_on = {"linux"}, status = "waiting"})
	f.no_address = true
	quiet_tick(d)
	testing.expect(t, strings.contains(d.backoff["a-1"].err, "got no network address"), d.backoff["a-1"].err)
	testing.expect(t, f.creates == 1 && len(f.machines) == 0 && len(fj_fake.runners) == 0)
	testing.expect_value(t, d.trouble["lin"].failures, 1)

	// If that can't be known, the job goes out as ever.
	f.address_err = "fake: no answer"
	drop_backoff(d, "a-1")
	tick(d)
	testing.expect_value(t, len(f.machines), 1)
	testing.expect(t, "/run/orcjo/job.json" in f.machines[0].files)
}

@(private = "file")
drop_backoff :: proc(d: ^Daemon, handle: string) {
	if handle in d.backoff {
		k, b := delete_key(&d.backoff, handle)
		delete(k)
		delete(b.err)
	}
}

// Machines that switch themselves off without their job: the job waits before it gets another, and
// the pool makes fewer and fewer until one works.
@(test)
test_daemon_holds_back_pool_in_trouble :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("trouble2", 0)
	add_job :: proc(fj_fake: ^Fj_Fake, id: i64, handle: string) {
		append(&fj_fake.jobs, Fj_Job{id = id, repo_id = 5, handle = handle, runs_on = slice.clone([]string{"linux"}), status = "waiting"})
	}
	all_off :: proc(f: ^Fake_Provider) {
		for &m in f.machines {
			m.status = strings.clone("stopped")
		}
	}

	// One such machine: its job waits, and says why. Another job is not held up.
	add_job(fj_fake, 1, "b-1")
	tick(d)
	testing.expect_value(t, f.creates, 1)
	all_off(f)
	quiet_tick(d)
	quiet_tick(d)
	testing.expect_value(t, f.creates, 1)
	testing.expect(t, strings.contains(d.backoff["b-1"].err, "powered off before its runner took the job"), d.backoff["b-1"].err)
	testing.expect(t, "lin" in d.pool_failed && d.trouble["lin"].failures == 1)
	add_job(fj_fake, 2, "b-2")
	tick(d)
	testing.expect_value(t, f.creates, 2)

	// The second in a row: now no job gets a machine there, however many wait.
	all_off(f)
	quiet_tick(d)
	testing.expect_value(t, d.trouble["lin"].failures, 2)
	add_job(fj_fake, 3, "b-3")
	drop_backoff(d, "b-1")
	quiet_tick(d)
	testing.expect_value(t, f.creates, 2)

	// Once that is over the next ones try, and one whose job runs ends the trouble.
	tr := &d.trouble["lin"]
	tr.until = {}
	tr.since = time.time_add(tr.since, -time.Minute)
	tick(d)
	testing.expect(t, f.creates > 2)
	for &j in fj_fake.jobs {
		if j.handle == "b-3" || j.handle == "b-1" {
			j.status = "running"
		}
	}
	tick(d)
	testing.expect(t, "lin" not_in d.trouble)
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

// One repository can't fill a pool that says so.
@(test)
test_daemon_repo_max :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("repomax", 0)
	d.shared = shared_make(d.cfg)
	d.cfg.pools[0].max, d.cfg.pools[0].repo_max = 4, 2
	for repo, i in ([]i64{5, 5, 5, 6, 5}) {
		append(&fj_fake.jobs, Fj_Job{id = i64(20 + i), repo_id = repo, handle = fmt.aprintf("q-%d", i), runs_on = {"linux"}, status = "waiting"})
	}
	handles :: proc(f: ^Fake_Provider) -> string {
		out := make([dynamic]string, context.temp_allocator)
		for m in f.machines {
			o, _ := parse_owned(Machine{tags = m.tags})
			append(&out, o.handle)
		}
		slice.sort(out[:])
		return strings.join(out[:], " ", context.temp_allocator)
	}
	for _ in 0 ..< 4 { // the launches of this tick count, and then the machines; names come one a tick
		tick(d)
		testing.expect_value(t, handles(f), "q-0 q-1 q-3")
	}
	why := ""
	for j in d.shared.cur.jobs {
		if j.id == 22 {
			why = j.why
		}
	}
	testing.expect_value(t, why, "lin: quonic/trusted already has 2 machines there, the most for one repository")

	// One of its jobs is done: the oldest that waits is next.
	ordered_remove(&fj_fake.jobs, 0)
	for &m in f.machines {
		if o, _ := parse_owned(Machine{tags = m.tags}); o.handle == "q-0" {
			m.status = "stopped"
		}
	}
	tick(d)
	testing.expect_value(t, handles(f), "q-1 q-2 q-3")

	// A warm machine is no way around it.
	d.cfg.warm = true
	d.cfg.pools[0].warm = 1
	tick(d)
	tick(d)
	testing.expect_value(t, len(f.machines), 4)
	testing.expect_value(t, handles(f), " q-1 q-2 q-3")
	append(&fj_fake.jobs, Fj_Job{id = 30, repo_id = 6, handle = "q-9", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, handles(f), "q-1 q-2 q-3 q-9")

	// Launches in flight count too: this repository has no machine yet, but two on the way.
	d.view.repo_use = nil
	d.cfg.pools[0].max, d.cfg.pools[0].warm = 10, 0
	for handle in ([]string{"q-7", "q-8"}) {
		d.launching[strings.clone(handle)] = Launch{pool = "lin", repo_id = 7}
	}
	append(&fj_fake.jobs, Fj_Job{id = 31, repo_id = 7, handle = "q-6", runs_on = {"linux"}, status = "waiting"})
	run_tick(d)
	free_all(context.temp_allocator)
	delete_key(&d.launching, "q-7")
	delete_key(&d.launching, "q-8")
	wait_for_launches(d)
	testing.expect_value(t, handles(f), "q-1 q-2 q-3 q-9")
	tick(d)
	testing.expect_value(t, handles(f), "q-1 q-2 q-3 q-6 q-9")
}

// What a machine that failed wrote last goes into the history before the machine goes.
@(test)
test_daemon_keeps_last_words :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	d, f, fj_fake := fake_daemon("lastwords", 0)
	d.cfg.web.data_dir = dir
	d.cfg.web.history_days = 90
	d.cfg.pools[0].max = 1
	err: string
	d.history, err = history_open(d.cfg)
	testing.expect_value(t, err, "")
	defer history_close(d.history)
	db := d.history.db
	kept :: proc(t: ^testing.T, db: Db, want: int, loc := #caller_location) -> (why, text, failed: string) {
		n, _ := db_int(db, "SELECT count(*) FROM machine_logs")
		testing.expect_value(t, int(n), want, loc = loc)
		rows, err := db_query(db, "SELECT handle, pool, machine, why, log, error FROM machine_logs ORDER BY id DESC")
		testing.expect_value(t, err, "", loc = loc)
		defer db_done(&rows)
		if found, _ := db_next(&rows); !found {
			return
		}
		testing.expect(t, db_col_text(rows, 0) == "abc-1" && db_col_text(rows, 1) == "lin" && strings.has_prefix(db_col_text(rows, 2), "fk/m"), loc = loc)
		return db_col_text(rows, 3), db_col_text(rows, 4), db_col_text(rows, 5)
	}
	again :: proc(d: ^Daemon) { // the job may be launched again
		clear(&d.trouble)
		if "abc-1" in d.backoff {
			k, b := delete_key(&d.backoff, "abc-1")
			delete(k)
			delete(b.err)
		}
	}

	// A launch that fails while the machine runs. The runner's token is not kept.
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "ABC-1", runs_on = {"linux"}, status = "waiting"})
	f.fail_write, f.last_words = "/run/orcjo/job.json", "it has token-1 <b>"
	quiet_tick(d)
	testing.expect_value(t, len(f.machines), 0)
	tick(d) // writes what the last one left
	why, text, failed := kept(t, db, 1)
	testing.expect(t, strings.contains(why, "can't write") && text == "it has … <b>" && failed == "", text)

	// A job that nobody takes: the poll does not wait for the machine, whose place stays taken.
	f.fail_write, f.last_words = "", ""
	again(d)
	tick(d)
	testing.expect_value(t, len(f.machines), 1)
	d.cfg.pools[0].assign_timeout = 0 // the fake's machines are 1 second old
	append(&fj_fake.jobs, Fj_Job{id = 12, repo_id = 5, handle = "ABC-2", runs_on = {"linux"}, status = "waiting"}) // it would like the place
	sync.atomic_store(&f.hold_logs, true)
	for _ in 0 ..< 3 {
		run_tick(d)
		free_all(context.temp_allocator)
	}
	testing.expect_value(t, len(d.leaving), 1)
	testing.expect_value(t, len(f.machines), 1)
	testing.expect_value(t, f.creates, 2)
	pop(&fj_fake.jobs)
	d.shared = shared_make(d.cfg)
	d.shared.restart_at = time.time_add(time.now(), -2 * time.Second)
	testing.expect(t, !restart_due(d), "a restart waits for it")
	f.logs_err = "no: 0123456789abcdef0123456789abcdef"
	sync.atomic_store(&f.hold_logs, false)
	wait_for_launches(d)
	testing.expect(t, restart_due(d))
	d.shared.restart_at = {}
	testing.expect_value(t, len(d.leaving), 0)
	testing.expect_value(t, len(f.machines), 0)
	testing.expect_value(t, f.logs_read, 2)
	testing.expect(t, "abc-1" in d.backoff)
	again(d)
	tick(d) // launches it again
	why, text, failed = kept(t, db, 2)
	testing.expect(t, strings.contains(why, "not taken") && text == "" && failed == "no: …", failed)

	// Its runner takes the job while its words are read: it stays.
	sync.atomic_store(&f.hold_logs, true)
	run_tick(d)
	free_all(context.temp_allocator)
	testing.expect_value(t, len(d.leaving), 1)
	testing.expect_value(t, len(fj_fake.runners), 1)
	sync.mutex_lock(&fj_fake.mu)
	fj_fake.runners[0].status = "active"
	sync.mutex_unlock(&fj_fake.mu)
	d.cfg.pools[0].assign_timeout = 600
	sync.atomic_store(&f.hold_logs, false)
	wait_for_launches(d)
	testing.expect(t, len(f.machines) == 1 && len(d.leaving) == 0 && len(fj_fake.runners) == 1)
	tick(d)
	kept(t, db, 2)

	// It can't be destroyed at first: that is tried again, but its words are heard once.
	d.cfg.pools[0].assign_timeout = 0
	fj_fake.runners[0].status = "idle"
	f.fail_destroy = true
	read := f.logs_read
	for _ in 0 ..< 3 {
		quiet_tick(d)
	}
	testing.expect(t, len(f.machines) == 1 && f.logs_read == read + 1)
	kept(t, db, 3)
	f.fail_destroy = false
	d.cfg.pools[0].assign_timeout = 600
	f.machines[0].status = "stopped"
	tick(d)
	again(d)
	tick(d)
	testing.expect_value(t, len(d.given_up), 0)

	// One that switches itself off without its job. Only the newest logs of a job stay.
	d.cfg.pools[0].assign_timeout = 600
	for i in 0 ..< 3 {
		testing.expect_value(t, len(f.machines), 1)
		f.last_words = fmt.aprintf("off %d", i)
		f.machines[0].status = "stopped"
		tick(d)
		testing.expect_value(t, len(f.machines), 0)
		again(d)
		tick(d)
	}
	why, text, failed = kept(t, db, MACHINE_LOGS_PER_JOB)
	testing.expect(t, strings.contains(why, "powered off before") && text == "off 2", why)

	// One whose job is done has nothing to say.
	clear(&fj_fake.jobs)
	fj_fake.done[11] = Fj_Job{id = 11, status = "success"}
	f.machines[0].status = "stopped"
	read = f.logs_read
	tick(d)
	tick(d)
	testing.expect_value(t, len(f.machines), 0)
	testing.expect_value(t, f.logs_read, read)
	kept(t, db, MACHINE_LOGS_PER_JOB)

	// Nor has one that never ran, and that an agent did not answer is said already.
	_, err = db_run(db, "DELETE FROM machine_logs")
	testing.expect_value(t, err, "")
	append(&fj_fake.jobs, Fj_Job{id = 13, repo_id = 5, handle = "ABC-3", runs_on = {"linux"}, status = "waiting"})
	f.fail_start = true
	quiet_tick(d)
	testing.expect_value(t, f.logs_read, read)
	f.fail_start, f.last_words, f.mute = false, "", true
	d.cfg.pools[0].boot_timeout = 0
	{
		k, b := delete_key(&d.backoff, "abc-3")
		delete(k)
		delete(b.err)
	}
	quiet_tick(d)
	testing.expect_value(t, f.logs_read, read + 1)
	clear(&fj_fake.jobs)
	tick(d)
	kept(t, db, 0)
	f.last_words = "a container has a log all the same"
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "ABC-1", runs_on = {"linux"}, status = "waiting"})
	quiet_tick(d)
	tick(d)
	kept(t, db, 1)

	testing.expect_value(t, history_prune(db, time.time_to_unix(time.now()) + 10), "")
	kept(t, db, 0)
}

// A machine that failed at its job stays for a while, if its pool says so.
@(test)
test_daemon_keeps_failed_machines :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("keep", 0)
	d.shared = shared_make(d.cfg)
	d.cfg.pools[0].keep_failed = 600
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "ABC-1", runs_on = {"linux"}, status = "waiting"})
	again :: proc(d: ^Daemon) { // the job may be launched again
		clear(&d.trouble)
		if "abc-1" in d.backoff {
			k, b := delete_key(&d.backoff, "abc-1")
			delete(k)
			delete(b.err)
		}
	}
	state_of :: proc(d: ^Daemon, id: string) -> (s: Machine_State, seconds: i64) {
		for m in d.shared.cur.machines {
			if m.id == id {
				return m.state, m.seconds
			}
		}
		return .Stopped, -1
	}

	// A launch that fails: the machine stays, without its runner.
	f.fail_write = "/run/orcjo/job.json"
	quiet_tick(d)
	testing.expect_value(t, fake_ids(f), "m1")
	testing.expect_value(t, len(fj_fake.runners), 0)
	o, ok := parse_owned(Machine{id = "m1", tags = f.machines[0].tags})
	testing.expect(t, ok && o.kept && o.handle == "abc-1" && o.template == "tpl", f.machines[0].tags)
	testing.expect(t, o.until >= time.time_to_unix(time.now()) + 590 && o.until <= time.time_to_unix(time.now()) + 600)

	// The job gets another machine in the other place. It fails too, and goes: one is kept.
	again(d)
	quiet_tick(d)
	testing.expect_value(t, f.creates, 2)
	testing.expect_value(t, fake_ids(f), "m1")
	testing.expect_value(t, len(fj_fake.deleted), 2)

	// One that works, next to the kept one, with which the pool is full. The list still has the kept
	// one's old tags: nothing is done twice, and the job is not taken for one that has a machine.
	f.fail_write = ""
	f.old_tags = vm_tags("lin", "abc-1", 1, 11, 5, "tpl", 0, context.allocator)
	append(&fj_fake.jobs, Fj_Job{id = 12, repo_id = 5, handle = "ABC-2", runs_on = {"linux"}, status = "waiting"})
	again(d)
	tick(d)
	testing.expect_value(t, fake_ids(f), "m1 m3")
	tick(d)
	testing.expect_value(t, f.creates, 3)
	f.old_tags = ""
	tick(d)
	testing.expect_value(t, fake_ids(f), "m1 m3")
	s, left := state_of(d, "m1")
	testing.expect(t, s == .Kept && left > 580 && left <= 600)
	s, _ = state_of(d, "m3")
	testing.expect_value(t, s, Machine_State.Running)
	testing.expect(t, d.shared.cur.pools[0].kept == 1 && d.shared.cur.pools[0].jobs == 1)

	// A restart: the tags say it all.
	kept_drop(d, "fk/m1")
	tick(d)
	testing.expect(t, "fk/m1" in d.kept && len(f.machines) == 2)

	// Someone has seen enough of it, and the second job gets its place.
	removal_ask(d.shared, "fk/m1", "abc-1", "jo")
	tick(d)
	testing.expect_value(t, len(d.kept), 0)
	testing.expect_value(t, fake_ids(f), "m3 m4")

	// Not taken: kept. The job waits until its runner is gone and its words are read.
	ordered_remove(&fj_fake.jobs, 1)
	f.machines[1].status = "stopped" // m4's job is done
	tick(d)
	d.cfg.pools[0].assign_timeout = 0
	d.history = new(History) // so that words are read
	d.history.metrics = metrics_make(d.cfg.pools)
	d.history.batch = new(Event_Batch)
	err: string
	d.history.db, err = db_open(":memory:")
	testing.expect_value(t, err, "")
	f.last_words = "hm"
	sync.atomic_store(&f.hold_logs, true)
	for _ in 0 ..< 3 {
		run_tick(d)
		free_all(context.temp_allocator)
	}
	testing.expect(t, f.creates == 4 && len(d.leaving) == 1, "the job waits")
	d.cfg.pools[0].assign_timeout = 600
	sync.atomic_store(&f.hold_logs, false)
	wait_for_launches(d)
	again(d)
	tick(d)
	testing.expect_value(t, fake_ids(f), "m3 m5")
	tick(d)
	n, _ := db_int(d.history.db, "SELECT count(*) FROM machine_logs WHERE kept > 0 AND log = 'hm'")
	testing.expect_value(t, n, 1)
	n, _ = db_int(d.history.db, "SELECT count(*) FROM jobs WHERE handle = 'abc-1' AND ended = 0") // it goes on
	testing.expect_value(t, n, 1)

	// Its time is over, also while it is off.
	f.machines[0].status = "stopped"
	tick(d)
	testing.expect_value(t, fake_ids(f), "m3 m5")
	f.machines[0].tags = kept_tags("lin", "abc-1", 11, 5, "tpl", time.time_to_unix(time.now()) - 1, context.allocator)
	tick(d)
	testing.expect_value(t, fake_ids(f), "m5")

	// It is not kept if Forgejo does not delete its runner, if it can't get its tags, or if that would
	// be past max_lifetime.
	p := d.cfg.pools[0]
	m := Owned_Vm{id = "m5", pool = "lin", handle = "abc-1", runner_id = 99, template = "tpl"}
	{
		context.logger = log.nil_logger()
		fj_fake.down = true
		testing.expect_value(t, machine_keep(d, p, m, 0), 0)
		fj_fake.down = false
		f.fail_tags = true
		testing.expect_value(t, machine_keep(d, p, m, 0), 0)
		f.fail_tags = false
	}
	testing.expect_value(t, machine_keep(d, p, m, 3600 - 59), 0)
	testing.expect_value(t, len(d.kept), 0)
	until := machine_keep(d, p, m, 3600 - 100)
	testing.expect(t, until > 0 && until <= time.time_to_unix(time.now()) + 100)

	// Nobody wants any kept now.
	d.cfg.pools[0].keep_failed = 0
	tick(d)
	testing.expect_value(t, len(f.machines), 1) // a new one for the job
	testing.expect_value(t, f.machines[0].id, "m6")
}

// ---- warm_hours ----

@(test)
test_warm_hours :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// 1 January 1970 was a Thursday.
	at :: proc(days, hour, minute: i64) -> i64 {return days * 86400 + hour * 3600 + minute * 60}
	h, ok := parse_warm_hours({"Mon-Fri 08:00-18:00", "sat 10:00-14:30"})
	testing.expect(t, ok && len(h) == 2 && h[0] == {{1, 2, 3, 4, 5}, 480, 1080} && h[1] == {{6}, 600, 870})
	testing.expect_value(t, warm_hours_text(h), "Mon-Fri 08:00-18:00, Sat 10:00-14:30")
	testing.expect(t, !warm_hours_now(h, at(0, 7, 59), 0) && warm_hours_now(h, at(0, 8, 0), 0) && warm_hours_now(h, at(0, 17, 59), 0) && !warm_hours_now(h, at(0, 18, 0), 0))
	testing.expect(t, !warm_hours_now(h, at(2, 9, 0), 0) && warm_hours_now(h, at(2, 14, 29), 0) && !warm_hours_now(h, at(3, 12, 0), 0))
	// The server is 6 hours behind UTC: 13:59 UTC is 07:59 there, and Saturday 01:00 UTC is Friday.
	testing.expect(t, !warm_hours_now(h, at(0, 13, 59), -6 * 3600) && warm_hours_now(h, at(0, 14, 0), -6 * 3600))
	testing.expect(t, warm_hours_now({{{5}, 0, 1440}}, at(2, 1, 0), -6 * 3600))

	// Into the next day, over the end of the week, and every day.
	h, ok = parse_warm_hours({"Fri-Sun 22:00-6:00"})
	testing.expect(t, ok && h[0] == {{5, 6, 0}, 1320, 360})
	testing.expect_value(t, warm_hours_text(h), "Fri-Sun 22:00-06:00")
	testing.expect(t, !warm_hours_now(h, at(1, 5, 0), 0) && warm_hours_now(h, at(1, 22, 0), 0) && warm_hours_now(h, at(4, 5, 59), 0) && !warm_hours_now(h, at(4, 22, 0), 0))
	h, ok = parse_warm_hours({"00:00-24:00"})
	testing.expect(t, ok && warm_hours_now(h, at(5, 0, 0), 0) && warm_hours_now(h, at(5, 23, 59), 0))
	testing.expect_value(t, warm_hours_text(h), "00:00-24:00")
	h, ok = parse_warm_hours({})
	testing.expect(t, ok && warm_hours_now(h, 0, 0))

	for bad in ([]string{"", "Mon", "Mon-Fri", "8-18", "08:00", "08:00-", "08:00-08:00", "24:00-06:00", "08:00-24:01", "08:60-09:00", "-8:00-18:00", "Mon- 08:00-18:00", "Mon-Fry 08:00-18:00", "Mon Tue 08:00-18:00", "Mon-Fri 08:00 - 18:00", "08:00-18:00-20:00", "+8:00-18:00", "08:00:00-18:00"}) {
		_, ok = parse_warm_hours({bad})
		testing.expectf(t, !ok, "%q was taken", bad)
	}
}

@(test)
test_daemon_warm_hours :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("warmhours", 1)
	d.shared = shared_make(d.cfg)
	hours :: proc(d: ^Daemon, days_on: i64) { // one day, so many from today
		now := time.time_to_unix(time.now())
		h := make([]Warm_Hours, 1)
		h[0] = {{int(((now + server_offset(d, now)) / 86400 + days_on + 4) % 7)}, 0, 1440}
		d.cfg.pools[0].warm_hours = h
	}
	hours(d, 0)
	tick(d)
	tick(d)
	testing.expect_value(t, fake_handles(f), "warm")
	testing.expect(t, d.shared.cur.pools[0].warm_want == 1 && d.shared.cur.pools[0].warm_hours == "")

	// The hours are over: it goes, and no other comes. A job still gets a machine.
	hours(d, 3)
	tick(d)
	tick(d)
	testing.expect_value(t, fake_handles(f), "")
	testing.expect(t, d.shared.cur.pools[0].warm_want == 0 && strings.has_suffix(d.shared.cur.pools[0].warm_hours, " 00:00-24:00"))
	append(&fj_fake.jobs, Fj_Job{id = 20, repo_id = 5, handle = "q-0", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, fake_handles(f), "q-0")
}

// ---- max_memory ----

@(private = "file")
GIB :: 1 << 30

@(private = "file")
fake_handles :: proc(f: ^Fake_Provider) -> string {
	sync.guard(&f.mu)
	out := make([dynamic]string, context.temp_allocator)
	for m in f.machines {
		if o, ok := parse_owned(Machine{tags = m.tags}); ok {
			append(&out, "warm" if o.warm else o.handle)
		}
	}
	slice.sort(out[:])
	return strings.join(out[:], " ", context.temp_allocator)
}

@(private = "file")
fake_stop :: proc(f: ^Fake_Provider, handle: string) {
	sync.guard(&f.mu)
	for &m in f.machines {
		if o, _ := parse_owned(Machine{tags = m.tags}); o.handle == handle {
			m.status = "stopped"
		}
	}
}

// A job goes where there is memory for it, and waits if that is nowhere.
@(test)
test_daemon_max_memory :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("maxmemory", 0)
	f2 := add_provider(d, nil)
	d.shared = shared_make(d.cfg)
	d.cfg.pools[0].max, d.cfg.pools[1].max = 10, 10
	f.mem, f2.mem = 4 * GIB, 6 * GIB
	d.cfg.providers[0].max_memory = 8 * GIB
	d.cfg.providers[1].max_memory = 7 * GIB
	for i in 0 ..< 4 {
		append(&fj_fake.jobs, Fj_Job{id = i64(20 + i), repo_id = 5, handle = fmt.aprintf("q-%d", i), runs_on = {"linux"}, status = "waiting"})
	}
	for _ in 0 ..< 3 { // the launches of this tick count, and then the machines
		tick(d)
		testing.expect_value(t, fake_handles(f), "q-0 q-1")
		testing.expect_value(t, fake_handles(f2), "q-2")
		s := d.shared.cur
		testing.expect_value(t, s.providers[0].memory, "8 GiB of 8 GiB")
		testing.expect_value(t, s.providers[1].memory, "6 GiB of 7 GiB")
	}
	why := ""
	for j in d.shared.cur.jobs {
		if j.id == 23 {
			why = j.why
		}
	}
	testing.expect_value(t, why, "lin: it needs 4 GiB of memory, and OrcJo's machines use 8 GiB of the 8 GiB they may; more: it needs 6 GiB of memory, and OrcJo's machines use 6 GiB of the 7 GiB they may")

	// A machine that is off uses none. This one is destroyed in the same tick; the memory it had is
	// there at once.
	ordered_remove(&fj_fake.jobs, 0)
	fake_stop(f, "q-0")
	tick(d)
	testing.expect_value(t, fake_handles(f), "q-1 q-3")
	testing.expect_value(t, len(d.making), 0)

	// A launch that fails gives its memory back.
	ordered_remove(&fj_fake.jobs, 0)
	fake_stop(f, "q-1")
	append(&fj_fake.jobs, Fj_Job{id = 30, repo_id = 5, handle = "q-4", runs_on = {"linux"}, status = "waiting"})
	f.fail_start = true
	{
		context.logger = log.nil_logger()
		tick(d)
	}
	f.fail_start = false
	testing.expect_value(t, fake_handles(f), "q-3")
	testing.expect_value(t, len(d.making), 0)
	append(&fj_fake.jobs, Fj_Job{id = 31, repo_id = 5, handle = "q-5", runs_on = {"linux"}, status = "waiting"})
	clear(&d.pool_failed)
	tick(d)
	testing.expect_value(t, fake_handles(f), "q-3 q-5")
}

// A job that waits for memory goes before warm machines: idle ones give way, if that is enough, and
// no new ones are made until it has its machine.
@(test)
test_daemon_warm_gives_way :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("givesway", 2)
	d.shared = shared_make(d.cfg)
	f.mem = 4 * GIB
	f.mem_of = make(map[string]i64)
	f.mem_of["big"] = 8 * GIB
	append(&f.machines, Fake_Machine{id = "big", tags = template_tags("big", 1, context.allocator), status = "stopped"})
	pools := make([]Pool, 2)
	pools[0], pools[1] = d.cfg.pools[0], d.cfg.pools[0]
	pools[1].name, pools[1].warm = "big", 0
	pools[1].labels = make([]string, 1)
	pools[1].labels[0] = "big"
	pools[1].templates = make([]Template, 1)
	pools[1].templates[0] = Template{id = "big"}
	d.cfg.pools = pools
	d.cfg.providers[0].max_memory = 12 * GIB
	d.cfg.pools[0].max = 5
	tick(d)
	testing.expect_value(t, fake_handles(f), "warm warm")

	// One of the two is enough; the next tick starts the job.
	append(&fj_fake.jobs, Fj_Job{id = 20, repo_id = 5, handle = "q-0", runs_on = {"big"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, fake_handles(f), "warm")
	tick(d)
	testing.expect_value(t, fake_handles(f), "q-0 warm")
	tick(d)
	testing.expect_value(t, fake_handles(f), "q-0 warm") // no room for the second

	// It would not help another big job to destroy the one that is left.
	append(&fj_fake.jobs, Fj_Job{id = 21, repo_id = 5, handle = "q-1", runs_on = {"big"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, fake_handles(f), "q-0 warm")

	// The first is done: the second is next, and then the warm ones are.
	ordered_remove(&fj_fake.jobs, 0)
	fake_stop(f, "q-0")
	tick(d)
	testing.expect_value(t, fake_handles(f), "q-1 warm")
	clear(&fj_fake.jobs)
	fake_stop(f, "q-1")
	tick(d)
	testing.expect_value(t, fake_handles(f), "warm warm")

	// A job that can never fit takes nobody's machine.
	d.cfg.providers[0].max_memory = 7 * GIB
	append(&fj_fake.jobs, Fj_Job{id = 22, repo_id = 5, handle = "q-2", runs_on = {"big"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, fake_handles(f), "warm warm")
	testing.expect_value(t, d.shared.cur.jobs[0].why, "big: it needs 8 GiB of memory, and OrcJo may use 7 GiB")
}

// A build that is due waits for memory too, and then gets it before new machines do.
@(test)
test_daemon_build_waits_for_memory :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("buildmemory", 0)
	f.mem = 4 * GIB
	d.cfg.providers[0].max_memory = 4 * GIB
	append(&fj_fake.jobs, Fj_Job{id = 20, repo_id = 5, handle = "q-0", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, fake_handles(f), "q-0")
	templates := d.cfg.pools[0].templates
	define(d, Rebuild{every = 3600})
	d.cfg.pools[0].templates = templates
	d.cfg.pools[0].warm = 1
	tick(d)
	s := d.shared.cur
	testing.expect(t, s.targets[0].building == "")
	testing.expect_value(t, s.targets[0].waits, "it needs 4 GiB of memory, and OrcJo's machines use 4 GiB of the 4 GiB they may")

	// The job is done: the build starts, and not a warm machine.
	clear(&fj_fake.jobs)
	fake_stop(f, "q-0")
	sync.atomic_store(&f.hold_build, true)
	tick(d) // destroys it; what it used is free at once, but builds come before that in a tick
	tick(d)
	wait_for_build_start(t, f, 1)
	tick(d)
	testing.expect_value(t, fake_handles(f), "")
	testing.expect(t, d.shared.cur.targets[0].building != "" && d.shared.cur.targets[0].waits == "")
	testing.expect_value(t, d.shared.cur.providers[0].memory, "4 GiB of 4 GiB")
	tick(d)
	testing.expect_value(t, fake_handles(f), "")
	sync.atomic_store(&f.hold_build, false)
	wait_for_builds(d)
	tick(d)
	testing.expect_value(t, fake_handles(f), "warm")

	// The next one: the warm machine gives way.
	age(f, "t2", 1)
	tick(d)
	testing.expect_value(t, fake_handles(f), "")
	tick(d)
	wait_for_builds(d)
	testing.expect_value(t, f.builds, 2)
}

// What counts, and where: each node has the limit to itself.
@(test)
test_memory_used :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	d, _, _ := fake_daemon("memoryused", 0)
	d.cfg.providers[0].max_memory = 16 * GIB
	tags := vm_tags("lin", "h-1", 1, 2, 3, "tpl")
	machines := []Machine {
		{id = "1", node = "a", status = "running", tags = tags, mem = 4 * GIB},
		{id = "2", node = "a", status = "stopped", tags = tags, mem = 4 * GIB}, // done, or kept
		{id = "3", node = "a", status = "stopped", tags = vm_tags("lin", "h-2", 1, 2, 3, "tpl"), mem = 2 * GIB}, // a launch is about to start it
		{id = "4", node = "a", status = "running", tags = "someone-else", mem = 64 * GIB},
		{id = "5", node = "a", status = "stopped", tags = template_tags("lin", 1), template = true, mem = 4 * GIB},
		{id = "6", node = "b", status = "running", tags = build_tags("lin"), mem = 4 * GIB},
		{id = "7", node = "b", status = "stopped", tags = warm_tags("lin", "tpl"), mem = 1 * GIB}, // a refill has cloned it
		{id = "tpl", node = "d", status = "stopped", tags = template_tags("lin", 1), template = true, mem = 5 * GIB},
		{id = "8", node = "d", status = "stopped", tags = warm_tags("lin", "tpl")}, // started, but the list lags behind
		{id = "9", node = "e", status = "stopped", mem = 4 * GIB}, // a clone that has no tags yet
		{id = "10", node = "f", status = "stopped", tags = template_tags("lin", 1), mem = 4 * GIB}, // or still its template's
		{id = "11", node = "g", status = "running", tags = kept_tags("lin", "h-4", 2, 3, "tpl", 99), mem = 4 * GIB}, // its job starts again
		{id = "12", node = "h", status = "running", tags = build_tags("lin")}, // a build's, listed without its memory
	}
	making := []Making {
		{node = "a", mem = 2 * GIB, handle = "h-2"},
		{node = "b", mem = 1 * GIB, machine = "fk/7"},
		{node = "b", mem = 4 * GIB, machine = "fk/6"},
		{node = "c", mem = 3 * GIB, handle = "h-3"}, // not listed yet
		{node = "c", mem = 3 * GIB},
		{node = "e", mem = 4 * GIB, machine = "fk/9"},
		{node = "f", mem = 4 * GIB, machine = "fk/10"},
		{node = "g", mem = 4 * GIB, handle = "h-4"},
		{node = "h", mem = 4 * GIB, machine = "fk/12"},
	}
	used := memory_used(d, {{ok = true, machines = machines}}, making)
	testing.expect_value(t, used[{0, "a"}], 6 * GIB)
	testing.expect_value(t, used[{0, "b"}], 5 * GIB)
	testing.expect_value(t, used[{0, "c"}], 6 * GIB)
	testing.expect_value(t, used[{0, "d"}], 5 * GIB)
	testing.expect_value(t, used[{0, "e"}], 4 * GIB)
	testing.expect_value(t, used[{0, "f"}], 4 * GIB)
	testing.expect_value(t, used[{0, "g"}], 8 * GIB)
	testing.expect_value(t, used[{0, "h"}], 4 * GIB)
	for node in ([]string{"e", "f", "g", "h"}) {
		delete_key(&used, Mem_Place{0, node})
	}
	d.view.memory = used
	testing.expect_value(t, memory_text(d, 0), "6 GiB on a, 5 GiB on b, 6 GiB on c, 5 GiB on d of 16 GiB")
	testing.expect(t, memory_fits(d, {0, "a"}, 10 * GIB) && !memory_fits(d, {0, "a"}, 10 * GIB + 1) && memory_fits(d, {0, "e"}, 16 * GIB))

	// Of two nodes, the one with more memory free is full for OrcJo: the other it is.
	pool := d.cfg.pools[0]
	pool.templates = {{node = "a", id = "tpl"}, {node = "b", id = "tpl"}}
	tp := []Tick_Provider{{ok = true, machines = {{id = "tpl", node = "a", template = true, mem = 12 * GIB}, {id = "tpl", node = "b", template = true, mem = 8 * GIB}}, nodes = {loaded = true, ok = true, nodes = {{name = "a", online = true, maxmem = 100 * GIB}, {name = "b", online = true, maxmem = 50 * GIB}}}}}
	tpl, _, ok := place(d, pool, tp)
	testing.expect(t, ok && tpl.node == "b")
	testing.expect_value(t, d.view.memory[{0, "b"}], 13 * GIB)
	short: []Mem_Need
	_, short, ok = place(d, pool, tp)
	testing.expect(t, !ok && len(short) == 2 && short[0] == {{0, "a"}, 12 * GIB} && short[1] == {{0, "b"}, 8 * GIB})
	// A host, whose own memory OrcJo does not know: one poll gets as many machines there as max_memory
	// allows, also after a pool that has no template yet.
	clear(&d.view.memory)
	host := []Tick_Provider{{ok = true, machines = {{id = "tpl", template = true, mem = 4 * GIB}}}}
	pool.templates = nil
	_, short, ok = place(d, pool, host)
	testing.expect(t, !ok && len(short) == 0)
	pool.templates = {{id = "tpl"}}
	for _ in 0 ..< 4 {
		tpl, _, ok = place(d, pool, host)
		testing.expect(t, ok && tpl.id == "tpl")
	}
	_, short, ok = place(d, pool, host)
	testing.expect(t, !ok && len(short) == 1 && short[0] == {{0, ""}, 4 * GIB})
	testing.expect_value(t, gib_text(1536 << 20), "1.5 GiB")
	testing.expect_value(t, gib_text(512 << 20), "512 MiB")

	// Without a limit nothing is counted.
	d.cfg.providers[0].max_memory = 0
	testing.expect_value(t, len(memory_used(d, {{ok = true, machines = machines}}, making)), 0)
	testing.expect(t, memory_fits(d, {0, "a"}, 999 * GIB))
	testing.expect_value(t, memory_text(d, 0), "")
}

// The provider gives the id of a kept machine to the next one. A list that lags behind shows that one
// with the old tags: it is no kept machine, and nothing happens to it.
@(test)
test_daemon_kept_id_in_use_again :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("keptagain", 0)
	d.shared = shared_make(d.cfg)
	d.cfg.pools[0].keep_failed = 600
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "ABC-1", runs_on = {"linux"}, status = "waiting"})
	f.fail_write = "/run/orcjo/job.json"
	quiet_tick(d)
	testing.expect(t, "fk/m1" in d.kept && fake_ids(f) == "m1")
	f.fail_write = ""

	// Someone removes it by hand. The same job's next machine gets its id.
	again :: proc(d: ^Daemon, f: ^Fake_Provider) {
		ordered_remove(&f.machines, 0)
		f.next = 0
		if "abc-1" in d.backoff {
			k, b := delete_key(&d.backoff, "abc-1")
			delete(k)
			delete(b.err)
		}
	}
	again(d, f)
	for i in 0 ..< 3 {
		tick(d)
		testing.expect_value(t, f.creates, 2)
		testing.expect_value(t, fake_ids(f), "m1")
		testing.expect_value(t, len(fj_fake.runners), 1)
		if i > 0 { // in the first tick the launch may or may not have ended
			testing.expect_value(t, d.shared.cur.machines[0].state, Machine_State.Running)
		}
	}
	// The entry of the one before goes, although its id is in use.
	k := d.kept["fk/m1"]
	k.at = time.time_add(time.now(), -2 * time.Minute)
	d.kept["fk/m1"] = k
	tick(d)
	testing.expect_value(t, len(d.kept), 0)

	// OrcJo removes one whose time is over, and its id is used at once, with the old tags in the list.
	old := kept_tags("lin", "abc-0", 10, 5, "tpl", time.time_to_unix(time.now()) - 1, context.allocator)
	clear(&fj_fake.jobs)
	job := strings.clone(f.machines[0].tags)
	f.machines[0].tags = old
	tick(d)
	testing.expect_value(t, fake_ids(f), "")
	append(&f.machines, Fake_Machine{id = "m1", tags = job, status = "running"})
	f.old_tags = old
	tick(d)
	testing.expect_value(t, fake_ids(f), "m1")
	testing.expect_value(t, len(d.kept), 0)
	f.old_tags = kept_tags("lin", "abc-0", 10, 5, "tpl", time.time_to_unix(time.now()) + 500, context.allocator)
	tick(d)
	testing.expect_value(t, len(d.kept), 0)

	// The same after a while, but a refill or a launch works on the machine.
	f.old_tags = old
	key_drop(&d.kept_gone, "fk/m1")
	key_put(&d.filling_vms, "fk/m1", true)
	run_tick(d)
	testing.expect_value(t, fake_ids(f), "m1")
	key_drop(&d.filling_vms, "fk/m1")
	d.launching[strings.clone("abc-9")] = Launch{pool = "lin", machine = strings.clone("fk/m1")}
	run_tick(d)
	free_all(context.temp_allocator)
	testing.expect_value(t, fake_ids(f), "m1")
	delete_key(&d.launching, "abc-9")
	// And without one it is what it seems to be.
	tick(d)
	testing.expect_value(t, fake_ids(f), "")
}

// A machine that answered, and then says nothing about what went wrong: the job's page says that much.
// One whose guest agent never answered has nothing to add to that.
@(test)
test_daemon_no_last_words :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	for mute, i in ([]bool{false, true}) {
		d, f, fj_fake := fake_daemon("nowords1" if mute else "nowords0", 0)
		d.history = new(History)
		d.history.metrics = metrics_make(d.cfg.pools)
		d.history.batch = new(Event_Batch)
		err: string
		d.history.db, err = db_open(":memory:")
		testing.expect_value(t, err, "")
		append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "ABC-1", runs_on = {"linux"}, status = "waiting"})
		f.logs_err, f.mute, f.fail_write = "no answer", mute, "/run/orcjo/job.json"
		if mute {
			d.cfg.pools[0].boot_timeout = 0
		}
		quiet_tick(d)
		quiet_tick(d)
		n, _ := db_int(d.history.db, "SELECT count(*) FROM machine_logs WHERE log = '' AND error = 'no answer'")
		testing.expect_value(t, int(n), 1 - i)
	}
}

// While a machine's last words are read, it has its place in the pool, and its job has a machine, also
// once it is noted as kept.
@(test)
test_daemon_kept_while_leaving :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("keptleaving", 0)
	d.cfg.pools[0].max = 1
	d.cfg.pools[0].keep_failed = 600
	tags := vm_tags("lin", "abc-1", 7, 11, 5, "tpl", 0, context.allocator)
	append(&f.machines, Fake_Machine{id = "m1", tags = tags, status = "running"})
	f.next = 1
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "ABC-1", runs_on = {"linux"}, status = "waiting"})
	append(&fj_fake.jobs, Fj_Job{id = 12, repo_id = 5, handle = "ABC-2", runs_on = {"linux"}, status = "waiting"})
	key_put(&d.kept, "fk/m1", Kept{pool = "lin", handle = strings.clone("abc-1"), runner = 7, until = time.time_to_unix(time.now()) + 600, at = time.now()})
	key_put(&d.leaving, "fk/m1", true)
	run_tick(d)
	free_all(context.temp_allocator)
	{
		sync.guard(&d.mu)
		testing.expect_value(t, f.creates + len(d.launching), 0) // no place
	}
	d.cfg.pools[0].max = 3
	run_tick(d)
	key_drop(&d.leaving, "fk/m1")
	wait_for_launches(d)
	testing.expect_value(t, f.creates, 1) // for the other job
	o, _ := parse_owned(Machine{tags = f.machines[1].tags})
	testing.expect_value(t, o.handle, "abc-2")
	tick(d)
	testing.expect_value(t, f.creates, 2) // and now for this one

	// A machine that was given up is that of one runner, not whatever has its id.
	d.history = new(History)
	d.history.metrics = metrics_make(d.cfg.pools)
	d.history.batch = new(Event_Batch)
	err: string
	d.history.db, err = db_open(":memory:")
	testing.expect_value(t, err, "")
	clear(&f.machines)
	clear(&fj_fake.jobs)
	clear(&d.kept)
	append(&fj_fake.jobs, Fj_Job{id = 13, repo_id = 5, handle = "ABC-3", runs_on = {"windows"}, status = "waiting"})
	f.last_words = "hm"
	for runner, i in ([]i64{8, 9}) { // the first was given up
		append(&f.machines, Fake_Machine{id = "m9", tags = vm_tags("lin", "abc-3", runner, 13, 5, "tpl", 0, context.allocator), status = "stopped"})
		key_put(&d.given_up, "fk/m9", 8)
		d.cfg.pools[0].keep_failed = 0
		tick(d)
		testing.expect_value(t, f.logs_read, i)
		testing.expect_value(t, fake_ids(f), "")
	}

	// One that is off does not say how old it is: no older than assign_timeout, as its job waited.
	d.cfg.pools[0].keep_failed = 600
	d.cfg.pools[0].max_lifetime = 1000
	d.cfg.pools[0].assign_timeout = 700
	append(&f.machines, Fake_Machine{id = "m10", tags = vm_tags("lin", "abc-3", 10, 13, 5, "tpl", 0, context.allocator), status = "stopped"})
	tick(d)
	k, found := d.kept["fk/m10"]
	testing.expect(t, found && k.until <= time.time_to_unix(time.now()) + 300 && k.until >= time.time_to_unix(time.now()) + 290)
}

// ---- template builds ----

// define makes the daemon build a template "lin" for its pool.
@(private = "file")
define :: proc(d: ^Daemon, rebuild: Rebuild, keep := 1) {
	base, _ := distro_by_name("fedora-45")
	defs := make([]Definition, 1)
	defs[0] = Definition{name = "lin", base = base, providers = make([]int, 1), rebuild = rebuild, keep = keep}
	d.cfg.definitions = defs
	named := make([]Template_Ref, 1)
	named[0] = Template_Ref{name = "lin"}
	d.cfg.pools[0].templates = nil
	d.cfg.pools[0].named = named
	d.shared = shared_make(d.cfg)
}

@(private = "file")
wait_for_builds :: proc(d: ^Daemon) {
	for {
		sync.mutex_lock(&d.mu)
		n := len(d.builds)
		sync.mutex_unlock(&d.mu)
		if n == 0 {
			return
		}
		time.sleep(2 * time.Millisecond)
	}
}

// wait_for_build_start waits for build number n: its thread counts it, some time after the tick that
// starts the thread.
@(private = "file")
wait_for_build_start :: proc(t: ^testing.T, f: ^Fake_Provider, n: int, loc := #caller_location) {
	started := 0
	since := time.now()
	for started < n && time.since(since) < 10 * time.Second {
		time.sleep(time.Millisecond)
		sync.guard(&f.mu)
		started = f.builds
	}
	testing.expect_value(t, started, n, loc = loc)
}

// age says that a template was built long ago.
@(private = "file")
age :: proc(f: ^Fake_Provider, id: string, built: i64) {
	sync.guard(&f.mu)
	for &m in f.machines {
		if m.id == id {
			m.tags = template_tags("lin", built, context.allocator)
		}
	}
}

@(private = "file")
fake_ids :: proc(f: ^Fake_Provider) -> string {
	sync.guard(&f.mu)
	ids := make([dynamic]string, context.temp_allocator)
	for m in f.machines {
		append(&ids, m.id)
	}
	return strings.join(ids[:], " ", context.temp_allocator)
}

// A definition with a schedule: built when there is none, built anew when it is due, and the ones
// replaced are removed beyond `keep`.
@(test)
test_daemon_builds_templates :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("builds", 0)
	define(d, Rebuild{every = 3600})
	now := time.time_to_unix(time.now())

	// Nothing is built yet: a build starts. Its machine is no template, and is left alone.
	sync.atomic_store(&f.hold_build, true)
	tick(d)
	s := d.shared.cur
	testing.expect_value(t, len(s.targets), 1)
	testing.expect(t, s.targets[0].building != "" && s.targets[0].template == "" && s.targets[0].definition == "lin" && s.targets[0].provider == "fk")
	testing.expect(t, s.pools[0].no_template)
	testing.expect_value(t, builds_active(d.shared), 1)
	tick(d)
	tick(d)
	tick(d)
	wait_for_build_start(t, f, 1)
	testing.expect_value(t, fake_ids(f), "t1")
	testing.expect_value(t, len(d.shared.cur.templates), 0)

	// It ends while a tick has the list of machines in hand, in which it is no template yet: no
	// second build starts for that. Then the pool has its template, and the schedule waits.
	f.end_build_in_list = true
	tick(d)
	wait_for_builds(d)
	testing.expect_value(t, f.builds, 1)
	testing.expect_value(t, f.built, 1)
	tick(d)
	s = d.shared.cur
	testing.expect(t, s.targets[0].building == "" && s.targets[0].template == "t1" && s.targets[0].failed == "")
	testing.expect(t, s.targets[0].built >= now && s.targets[0].next == s.targets[0].built + 3600)
	testing.expect(t, !s.pools[0].no_template)
	testing.expect(t, s.templates[0].id == "t1" && s.templates[0].state == .Used)
	testing.expect_value(t, builds_active(d.shared), 0)
	tick(d)
	testing.expect_value(t, f.builds, 1)

	// A job gets a machine from it.
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "B-1", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	testing.expect_value(t, fake_ids(f), "t1 m2")

	// It is due: a new one is built next to it, and takes over. The old one stays (keep = 1). While the
	// platform does not say yet that the new one is a template, the old one is no reason for a third.
	age(f, "t1", now - 7200)
	f.list_lags = "t3"
	tick(d)
	wait_for_builds(d)
	for _ in 0 ..< 3 {
		tick(d)
	}
	testing.expect_value(t, f.builds, 2)
	testing.expect_value(t, fake_ids(f), "t1 m2 t3")
	testing.expect_value(t, d.shared.cur.targets[0].template, "t1")
	f.list_lags = ""
	tick(d)
	tick(d)
	testing.expect_value(t, f.builds, 2)
	testing.expect_value(t, fake_ids(f), "t1 m2 t3")
	s = d.shared.cur
	testing.expect(t, s.targets[0].template == "t3")
	testing.expect(t, s.templates[0].id == "t3" && s.templates[0].state == .Used && s.templates[1].id == "t1" && s.templates[1].state == .Replaced)

	// The next one: the oldest goes, but not while a machine is made from it.
	age(f, "t1", now - 20000)
	age(f, "t3", now - 10000)
	tick(d)
	wait_for_builds(d)
	tick(d)
	tick(d)
	testing.expect_value(t, f.builds, 3)
	testing.expect_value(t, fake_ids(f), "t1 m2 t3 t4")
	fake_destroy(&d.cfg.providers[0], "", "m2")
	clear(&fj_fake.jobs)
	// The platform refuses: OrcJo does not try again with every poll.
	f.fail_remove = true
	{
		context.logger = log.nil_logger()
		tick(d)
		tick(d)
		tick(d)
	}
	testing.expect_value(t, f.removes, 1)
	testing.expect_value(t, fake_ids(f), "t1 t3 t4")
	f.fail_remove = false
	key_put(&d.remove_failed, "fk//t1", time.time_add(time.now(), -time.Second)) // ten minutes on
	tick(d)
	testing.expect_value(t, fake_ids(f), "t3 t4")
	testing.expect_value(t, len(d.remove_failed), 0)
	tick(d)
	testing.expect_value(t, fake_ids(f), "t3 t4")
	testing.expect_value(t, f.removes, 2)
}

// A build that fails is tried again later, not at once; someone who asks does not wait; a build
// that is stopped cleans up and stays stopped.
@(test)
test_daemon_build_fails_and_stops :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, _ := fake_daemon("buildfails", 0)
	define(d, Rebuild{every = 3600})
	d.notifier = notifier_make({url = "https://hook.example.com/"})
	f.fail_build = true
	{
		context.logger = log.nil_logger()
		tick(d)
		wait_for_builds(d)
		tick(d)
		tick(d)
	}
	s := d.shared.cur
	testing.expect_value(t, f.builds, 1)
	testing.expect_value(t, fake_ids(f), "")
	testing.expect(t, s.targets[0].failed == "fake: build failed" && s.targets[0].building == "" && time.diff(time.now(), s.targets[0].retry_at) > 5 * time.Minute, s.targets[0].failed)
	said(t, d, "Pool lin has no template. The build of template lin failed (fk). ")
	overview := render_overview(d.shared, time.now())
	testing.expect(t, strings.contains(overview, "The last build of template lin on fk failed") && !strings.contains(overview, "Everything is working"))

	// Someone asks: it is built now. Twice asked is one build.
	f.fail_build = false
	sync.atomic_store(&f.hold_build, true)
	{
		sync.guard(&d.shared.mu)
		build_ask(d.shared, "lin", "fk", "", "jo")
		build_ask(d.shared, "lin", "fk", "", "al")
		testing.expect_value(t, builds_active(d.shared), 1)
	}
	tick(d)
	s = d.shared.cur
	wait_for_build_start(t, f, 2)
	testing.expect(t, s.targets[0].building != "" && !s.targets[0].stopping)
	testing.expect_value(t, len(d.shared.build_asks), 0)

	// It is stopped: its machine goes, it counts as no failure, and the schedule leaves it alone.
	{
		sync.guard(&d.shared.mu)
		build_stop_ask(d.shared, s.targets[0].building, "jo")
	}
	tick(d)
	testing.expect(t, d.shared.cur.targets[0].stopping)
	wait_for_builds(d)
	tick(d)
	tick(d)
	s = d.shared.cur
	testing.expect_value(t, f.builds, 2)
	testing.expect_value(t, fake_ids(f), "")
	testing.expect(t, s.targets[0].building == "" && s.targets[0].failed == "" && time.diff(time.now(), s.targets[0].retry_at) > 30 * time.Minute)
	said(t, d, "") // stopping a build mends nothing
	testing.expect_value(t, len(d.shared.build_stops), 0)

	// A restart is wanted: no build starts, an ask is dropped, and a build that runs gives way.
	d.shared.restart_at = time.time_add(time.now(), -2 * time.Second)
	{
		sync.guard(&d.shared.mu)
		build_ask(d.shared, "lin", "fk", "", "jo")
	}
	tick(d)
	testing.expect_value(t, f.builds, 2)
	testing.expect_value(t, len(d.shared.build_asks), 0)
	testing.expect(t, restart_due(d))
	d.shared.restart_at = {}
	{
		sync.guard(&d.shared.mu)
		build_ask(d.shared, "lin", "fk", "", "jo")
	}
	tick(d)
	wait_for_build_start(t, f, 3)
	d.shared.restart_at = time.time_add(time.now(), -2 * time.Second)
	testing.expect(t, !restart_due(d), "a build runs")
	tick(d)
	wait_for_builds(d)
	testing.expect(t, restart_due(d))
	testing.expect_value(t, fake_ids(f), "")
}

// A machine a build left behind is removed, in the second tick that sees it. An ask waits while
// its provider does not answer.
@(test)
test_daemon_build_leftovers_and_waiting_asks :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, _ := fake_daemon("leftovers", 0)
	define(d, Rebuild{})
	append(&f.machines, Fake_Machine{id = strings.clone("old"), tags = strings.clone(build_tags("lin")), status = strings.clone("running")})
	append(&f.machines, Fake_Machine{id = strings.clone("tpl"), tags = template_tags("lin", 100, context.allocator), status = strings.clone("stopped")})
	append(&f.machines, Fake_Machine{id = strings.clone("other"), tags = strings.clone("someone-elses"), status = strings.clone("running")})
	tick(d)
	testing.expect_value(t, fake_ids(f), "old tpl other")
	{
		context.logger = log.nil_logger()
		tick(d)
	}
	testing.expect_value(t, fake_ids(f), "tpl other")
	testing.expect_value(t, f.builds, 0) // no schedule
	testing.expect(t, d.shared.cur.targets[0].next == 0 && d.shared.cur.targets[0].template == "tpl")

	f.fail_list = true
	{
		sync.guard(&d.shared.mu)
		build_ask(d.shared, "lin", "fk", "", "jo")
		build_ask(d.shared, "nothing", "fk", "", "jo") // OrcJo builds no such thing
	}
	{
		context.logger = log.nil_logger()
		tick(d)
	}
	testing.expect_value(t, f.builds, 0)
	testing.expect_value(t, len(d.shared.build_asks), 1)
	f.fail_list = false
	tick(d)
	wait_for_builds(d)
	testing.expect_value(t, f.builds, 1)
	testing.expect_value(t, len(d.shared.build_asks), 0)
}

// A template is removed when someone asks, if nothing uses it.
@(test)
test_daemon_removes_templates_on_request :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, _ := fake_daemon("tplremove", 0)
	define(d, Rebuild{})
	d.cfg.definitions = nil // the pool names it, but OrcJo does not build it
	append(&f.machines, Fake_Machine{id = strings.clone("a"), tags = template_tags("lin", 100, context.allocator), status = strings.clone("stopped")})
	append(&f.machines, Fake_Machine{id = strings.clone("b"), tags = template_tags("lin", 200, context.allocator), status = strings.clone("stopped")})
	append(&f.machines, Fake_Machine{id = strings.clone("c"), tags = template_tags("lin", 50, context.allocator), status = strings.clone("stopped")})
	tick(d)
	tick(d)
	testing.expect_value(t, fake_ids(f), "a b c") // nothing goes by itself
	{
		sync.guard(&d.shared.mu)
		_, found := removable_template_find(d.shared, "fk//a")
		testing.expect(t, found)
		_, found = removable_template_find(d.shared, "fk//b")
		testing.expect(t, !found, "the pool uses it")
		template_removal_ask(d.shared, "fk//a", "jo")
		template_removal_ask(d.shared, "fk//b", "jo")
		testing.expect(t, strings.contains(render_templates(d.shared, nil, Zone{}, time.now()), "Being removed"))
	}
	tick(d)
	testing.expect_value(t, fake_ids(f), "b c")
	testing.expect_value(t, len(d.shared.template_removals), 0)
	tick(d)
	testing.expect_value(t, fake_ids(f), "b c")
}

// A build in the history: its row, its log, and what a restart leaves of one that ran.
@(test)
test_daemon_writes_builds :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	dir, derr := os.make_directory_temp("", "orcjo-test-*", context.allocator)
	testing.expect(t, derr == nil)
	defer os.remove_all(dir)
	d, f, _ := fake_daemon("buildhistory", 0)
	define(d, Rebuild{})
	d.cfg.web.data_dir = dir
	d.cfg.web.history_days = 90
	err: string
	d.history, err = history_open(d.cfg)
	testing.expect_value(t, err, "")
	db := d.history.db

	sync.atomic_store(&f.hold_build, true)
	{
		sync.guard(&d.shared.mu)
		build_ask(d.shared, "lin", "fk", "", "jo <i>")
	}
	// The build's thread writes its output when it gets to it, and the tick after that stores it.
	for since := time.now(); time.since(since) < 10 * time.Second; {
		tick(d)
		if list, _ := builds_recent(db, 1); len(list) == 1 {
			if _, output, _, _ := build_find(db, list[0].handle); strings.contains(output, "output <b>") {
				break
			}
		}
		time.sleep(time.Millisecond)
	}
	tick(d)
	list, lerr := builds_recent(db, 10)
	testing.expect_value(t, lerr, "")
	testing.expect_value(t, len(list), 1)
	b := list[0]
	b.handle = strings.clone(b.handle) // a tick frees the temp allocator
	testing.expect(t, b.definition == "lin" && b.provider == "fk" && b.node == "" && b.why == "jo <i>" && b.ended == 0 && b.result == "" && b.started > 0)
	testing.expect_value(t, b.handle, d.shared.cur.targets[0].building)
	row, output, found, ferr := build_find(db, b.handle)
	testing.expect(t, found && ferr == "" && row.id == b.id)
	testing.expect(t, strings.contains(output, "fake build of lin") && strings.contains(output, "output <b>"), output)
	page: Page
	{
		sync.guard(&d.shared.mu)
		page = build_view(d.shared, row, output, Zone{}, time.now())
	}
	testing.expect(t, strings.contains(page.live, "Stop the build") && strings.contains(page.live, "output &lt;b&gt;") && strings.contains(page.live, "jo &lt;i&gt;") && !strings.contains(page.live, "<i>") && page.path != "")

	sync.atomic_store(&f.hold_build, false)
	wait_for_builds(d)
	tick(d)
	row, output, found, ferr = build_find(db, b.handle)
	testing.expect(t, found && row.ended >= row.started && row.result == "ok" && row.template == "t1" && row.error == "", row.result)
	testing.expect(t, strings.contains(output, "template t1 is ready"), output)
	{
		sync.guard(&d.shared.mu)
		page = build_view(d.shared, row, output, Zone{}, time.now())
		testing.expect(t, !strings.contains(page.live, "Stop the build") && strings.contains(page.live, "Built") && page.path == "")
		list, _ = builds_recent(db, 10)
		templates := render_templates(d.shared, list, Zone{}, time.now())
		testing.expect(t, strings.contains(templates, fmt.tprintf(`<a href="/templates/builds/%s"`, b.handle)) && strings.contains(templates, "jo &lt;i&gt;") && strings.contains(templates, "Build now"), templates)
	}
	_, _, found, _ = build_find(db, "nothing")
	testing.expect(t, !found)

	// One that fails says why.
	f.fail_build = true
	{
		sync.guard(&d.shared.mu)
		build_ask(d.shared, "lin", "fk", "", "")
	}
	{
		context.logger = log.nil_logger()
		tick(d)
		wait_for_builds(d)
		tick(d)
	}
	list, _ = builds_recent(db, 10)
	testing.expect_value(t, len(list), 2)
	testing.expect(t, list[0].result == "failed" && list[0].error == "fake: build failed" && list[0].template == "", list[0].error)

	// OrcJo ends while one runs: at the next start it is over.
	_, err = db_run(db, "INSERT INTO builds (handle, definition, provider, why, started) VALUES ('cut', 'lin', 'fk', '', 5)")
	testing.expect_value(t, err, "")
	history_close(d.history)
	d.history, err = history_open(d.cfg)
	testing.expect_value(t, err, "")
	defer history_close(d.history)
	row, _, found, _ = build_find(d.history.db, "cut")
	testing.expect(t, found && row.result == "failed" && row.ended > 0 && strings.contains(row.error, "OrcJo stopped"), row.error)
	// Old ones go with the rest of the history.
	testing.expect_value(t, history_prune(d.history.db, time.time_to_unix(time.now()) + 10), "")
	list, _ = builds_recent(d.history.db, 10)
	testing.expect_value(t, len(list), 0)
}

// Each job gets an address of its own at the cache server, or none if anything is unclear.
@(test)
test_daemon_gives_cache_address :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("joba", 0)
	KEY :: "0123456789abcdef0123456789abcdef"
	d.cfg.pools[0].max = 20
	// address runs one job, and returns what its job.json has.
	address :: proc(t: ^testing.T, d: ^Daemon, f: ^Fake_Provider, fj_fake: ^Fj_Fake, id, repo: i64) -> string {
		clear(&fj_fake.jobs)
		append(&fj_fake.jobs, Fj_Job{id = id, run_id = 9, repo_id = repo, handle = fmt.aprintf("k-%d", id), runs_on = d.cfg.pools[0].labels, status = "waiting"})
		n := len(f.machines)
		{
			context.logger = log.nil_logger()
			tick(d)
		}
		testing.expect_value(t, len(f.machines), n + 1)
		m: Job_Message
		testing.expect(t, json.unmarshal_string(f.machines[n].files["/run/orcjo/job.json"], &m, allocator = context.temp_allocator) == nil)
		return m.cache_url
	}
	fj_fake.run = {"push", "main", false}
	fj_fake.cache = 200
	testing.expect_value(t, address(t, d, f, fj_fake, 1, 5), "") // there is no [cache]
	testing.expect(t, !strings.contains(f.machines[0].files["/run/orcjo/job.json"], "cache_url"))

	d.cfg.cache = {url = "http://cache.joba", key = KEY}
	now := time.time_to_unix(time.now())
	read :: proc(t: ^testing.T, url: string, now: i64, loc := #caller_location) -> Cache_Pass {
		testing.expect(t, strings.has_prefix(url, "http://cache.joba/") && strings.has_suffix(url, "/") && cache_url_valid(url), url, loc = loc)
		p, ok := cache_pass_read(strings.trim_suffix(strings.trim_prefix(url, "http://cache.joba/"), "/"), KEY, now)
		testing.expect(t, ok, url, loc = loc)
		return p
	}
	p := read(t, address(t, d, f, fj_fake, 2, 5), now)
	testing.expect(t, p.repo == 5 && p.pr == 0 && p.expires >= now + 3600 + 600 && p.expires < now + 3600 + 660)
	fj_fake.run = {"pull_request", "#12", true}
	p = read(t, address(t, d, f, fj_fake, 3, 5), now)
	testing.expect(t, p.repo == 5 && p.pr == 12)

	// The job still runs if it can't have one.
	fj_fake.run = {"pull_request", "main", true}
	testing.expect_value(t, address(t, d, f, fj_fake, 4, 5), "")
	fj_fake.run = {"push", "main", false}
	fj_fake.cache = 0
	testing.expect_value(t, address(t, d, f, fj_fake, 5, 5), "")
	fj_fake.cache = 502
	testing.expect_value(t, address(t, d, f, fj_fake, 6, 5), "")
	fj_fake.cache = 200
	testing.expect_value(t, address(t, d, f, fj_fake, 7, 99), "") // a repository that can't be looked up
	read(t, address(t, d, f, fj_fake, 8, 5), now)
}

// A new template is tested before pools use it: its machine is nobody's, and gone afterwards. If it
// does not get ready for a job, the build has failed, and the template before stays in use.
@(test)
test_daemon_tests_templates :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, _ := fake_daemon("trial", 0)
	define(d, Rebuild{every = 3600})
	d.cfg.definitions[0].test = true
	f.last_words = "# orcjo-bootstrap\nwaiting for a job"
	sync.atomic_store(&f.hold_logs, true)
	tick(d)
	for tries := 0; tries < 5000; tries += 1 {
		if fake_ids(f) == "t1 m2" {
			break
		}
		time.sleep(time.Millisecond)
	}
	for _ in 0 ..< 3 {
		tick(d)
	}
	testing.expect_value(t, fake_ids(f), "t1 m2") // neither is a leftover
	testing.expect(t, d.shared.cur.pools[0].no_template && len(d.shared.cur.machines) == 0)
	{
		sync.guard(&f.mu)
		testing.expect(t, f.machines[1].tags == "orcjo-build;d-lin" && f.machines[1].template == "t1")
	}
	sync.atomic_store(&f.hold_logs, false)
	wait_for_builds(d)
	tick(d)
	testing.expect_value(t, fake_ids(f), "t1")
	testing.expect(t, !d.shared.cur.pools[0].no_template && d.shared.cur.targets[0].failed == "")

	// The next one is no good: its machine switches itself off.
	age(f, "t1", time.time_to_unix(time.now()) - 7200)
	f.last_words = "no bash"
	{
		context.logger = log.nil_logger()
		tick(d)
		for tries := 0; tries < 5000; tries += 1 { // it runs, and then it does not
			{
				sync.guard(&f.mu)
				if i := fake_find(f, "m4"); i >= 0 && f.machines[i].status == "running" {
					f.machines[i].status = "stopped"
					break
				}
			}
			time.sleep(time.Millisecond)
		}
		wait_for_builds(d)
		tick(d)
	}
	testing.expect_value(t, fake_ids(f), "t1")
	s := d.shared.cur
	testing.expect(t, s.targets[0].template == "t1" && strings.contains(s.targets[0].failed, "a machine made from it switched itself off"), s.targets[0].failed)

	// A build that is stopped in its test leaves nothing behind.
	f.mute = true
	build_ask(d.shared, "lin", "fk", "", "jo")
	tick(d)
	for tries := 0; tries < 5000 && fake_ids(f) != "t1 t5 m6"; tries += 1 {
		time.sleep(time.Millisecond)
	}
	testing.expect_value(t, fake_ids(f), "t1 t5 m6")
	builds_stop_all(d.shared, "jo")
	tick(d)
	wait_for_builds(d)
	tick(d)
	testing.expect_value(t, fake_ids(f), "t1")
}

// Someone sets a template aside: pools go back to the one before, and OrcJo does not build at once.
@(test)
test_daemon_goes_back :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("goback", 0)
	define(d, Rebuild{every = 3600}, keep = 1)
	now := time.time_to_unix(time.now())
	for id, i in ([]string{"a", "b", "c"}) {
		append(&f.machines, Fake_Machine{id = strings.clone(id), tags = template_tags("lin", now - 3000 + i64(i) * 1000, context.allocator), status = "stopped"})
	}
	d.cfg.definitions[0].keep = 2
	tick(d)
	used :: proc(d: ^Daemon) -> string {
		for v in d.shared.cur.templates {
			if v.state == .Used {
				return v.id
			}
		}
		return ""
	}
	view :: proc(d: ^Daemon, id: string) -> Template_View {
		for v in d.shared.cur.templates {
			if v.id == id {
				return v
			}
		}
		return {}
	}
	testing.expect_value(t, used(d), "c")
	testing.expect(t, view(d, "c").before == "b" && view(d, "b").before == "" && view(d, "a").before == "")

	// The provider does not answer: it waits.
	template_mark_ask(d.shared, "fk//c", "jo", true)
	f.fail_list = true
	{
		context.logger = log.nil_logger()
		tick(d)
	}
	f.fail_list = false
	testing.expect_value(t, len(d.shared.template_marks), 1)
	tick(d)
	tick(d)
	testing.expect_value(t, len(d.shared.template_marks), 0)
	testing.expect_value(t, used(d), "b")
	testing.expect(t, view(d, "c").state == .Rejected && view(d, "c").rejected && view(d, "b").before == "a")
	testing.expect_value(t, d.shared.cur.targets[0].template, "b")
	testing.expect_value(t, d.shared.cur.targets[0].next, now - 1000 + 3600) // from the last build
	testing.expect_value(t, f.builds, 0)
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "B-1", runs_on = {"linux"}, status = "waiting"})
	tick(d)
	testing.expect(t, f.machines[3].template == "b")
	clear(&fj_fake.jobs)
	fake_stop(f, "b-1")
	tick(d)

	// Taken back, and set aside again.
	template_mark_ask(d.shared, "fk//c", "jo", false)
	tick(d)
	tick(d)
	testing.expect_value(t, used(d), "c")
	template_mark_ask(d.shared, "fk//c", "jo", true)
	tick(d)
	// The oldest has none before it: it stays. Nor is there a template with this name.
	template_mark_ask(d.shared, "fk//b", "jo", true)
	tick(d)
	template_mark_ask(d.shared, "fk//a", "jo", true)
	template_mark_ask(d.shared, "fk//z", "jo", true)
	tick(d)
	tick(d)
	testing.expect_value(t, used(d), "a")
	testing.expect_value(t, len(d.shared.template_marks), 0)
	testing.expect_value(t, fake_ids(f), "a b c")

	// The next build takes their place. What was set aside goes, whatever `keep` says.
	build_ask(d.shared, "lin", "fk", "", "jo")
	tick(d)
	wait_for_builds(d)
	for _ in 0 ..< 4 {
		tick(d)
	}
	testing.expect_value(t, fake_ids(f), "a t2")
	testing.expect_value(t, used(d), "t2")
}

// Removing a template and going back to it in the same tick, in any order of asking: the pool must
// not be left without one.
@(test)
test_daemon_goes_back_and_removes :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	state :: proc(d: ^Daemon, id: string) -> Template_State {
		for v in d.shared.cur.templates {
			if v.id == id {
				return v.state
			}
		}
		return .Unused
	}
	setup :: proc(d: ^Daemon, f: ^Fake_Provider) {
		define(d, Rebuild{every = 3600 * 24}, keep = 1)
		now := time.time_to_unix(time.now())
		for id, i in ([]string{"a", "c"}) {
			append(&f.machines, Fake_Machine{id = strings.clone(id), tags = template_tags("lin", now - 3000 + i64(i) * 1000, context.allocator), status = "stopped"})
		}
		d.cfg.definitions[0].keep = 2
		tick(d)
	}

	// Both asked for: a goes, and c stays in use.
	d, f, _ := fake_daemon("back-remove", 0)
	setup(d, f)
	template_removal_ask(d.shared, "fk//a", "jo")
	template_mark_ask(d.shared, "fk//c", "jo", true)
	{
		context.logger = log.nil_logger()
		tick(d)
	}
	testing.expect_value(t, fake_ids(f), "c")
	// A list that still shows a a moment later: pools don't go back to it.
	append(&f.machines, Fake_Machine{id = strings.clone("a"), tags = template_tags("lin", 1000, context.allocator), status = "stopped"})
	template_mark_ask(d.shared, "fk//c", "jo", true)
	{
		context.logger = log.nil_logger()
		tick(d)
	}
	tick(d)
	testing.expect_value(t, state(d, "c"), Template_State.Used)
	testing.expect_value(t, len(d.shared.template_marks) + len(d.shared.template_removals), 0)
	// After a minute it is a template like any other.
	key_put(&d.removed, "fk//a", time.time_add(time.now(), -2 * TEMPLATE_GONE_HOLD))
	template_mark_ask(d.shared, "fk//c", "jo", true)
	tick(d)
	tick(d)
	testing.expect_value(t, len(d.removed), 0)
	testing.expect_value(t, state(d, "a"), Template_State.Used)

	// keep = 0: the older one would go in this tick, but pools go back to it.
	e, g, _ := fake_daemon("back-keep", 0)
	setup(e, g)
	e.cfg.definitions[0].keep = 0
	template_mark_ask(e.shared, "fk//c", "jo", true)
	tick(e)
	testing.expect_value(t, fake_ids(g), "a c")
	for _ in 0 ..< 3 {
		tick(e)
	}
	testing.expect_value(t, fake_ids(g), "a c")
	testing.expect_value(t, state(e, "a"), Template_State.Used)
	testing.expect_value(t, state(e, "c"), Template_State.Rejected)
}

// A kept machine whose time is over is only noted as gone when it is: otherwise it is tried again.
@(test)
test_daemon_kept_can_not_go :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, _ := fake_daemon("keptstays", 0)
	d.cfg.pools[0].keep_failed = 600
	append(&f.machines, Fake_Machine{id = "m1", tags = kept_tags("lin", "abc-1", 10, 5, "tpl", time.time_to_unix(time.now()) - 5, context.allocator), status = "stopped"})
	f.fail_destroy = true
	{
		context.logger = log.nil_logger()
		tick(d)
		tick(d)
	}
	testing.expect_value(t, fake_ids(f), "m1")
	testing.expect(t, "fk/m1" not_in d.kept_gone)
	f.fail_destroy = false
	tick(d)
	testing.expect_value(t, fake_ids(f), "")
	testing.expect(t, "fk/m1" in d.kept_gone)
}

// ---- answers that get lost, and things that fail halfway ----

// memory_history gives the daemon a history in memory.
@(private = "file")
memory_history :: proc(t: ^testing.T, d: ^Daemon) -> Db {
	d.history = new(History)
	d.history.keep_days = 90
	d.history.metrics = metrics_make(d.cfg.pools)
	d.history.batch = new(Event_Batch)
	err: string
	d.history.db, err = db_open(":memory:")
	testing.expect_value(t, err, "")
	return d.history.db
}

// A warm machine gets its job's tags, but the launch does not hear of it: the machine must not hold
// the job until assign_timeout. If it did not get them, it stays warm.
@(test)
test_daemon_lost_answer_to_tags :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("losttags", 1)
	tick(d)
	testing.expect_value(t, fake_ids(f), "m1")
	good := d.cfg.providers[0].type
	lossy := new(Provider_Type)
	lossy^ = good^
	lossy.set_tags = proc(p: ^Provider, node, id, tags, description: string) -> string {
		fake_set_tags(p, node, id, tags, description)
		return "fake: the answer got lost"
	}

	// It got the tags, and can't be destroyed at first either.
	d.cfg.providers[0].type = lossy
	append(&fj_fake.jobs, Fj_Job{id = 12, repo_id = 5, handle = "W-1", runs_on = {"linux"}, status = "waiting"})
	quiet_tick(d)
	d.cfg.providers[0].type = good
	testing.expect(t, strings.contains(f.machines[0].tags, "w-1"), f.machines[0].tags)
	testing.expect(t, len(fj_fake.runners) == 0 && "w-1" in d.backoff)
	f.fail_destroy = true
	quiet_tick(d)
	testing.expect(t, strings.has_prefix(fake_ids(f), "m1"), fake_ids(f))
	f.fail_destroy = false
	tick(d)
	testing.expect(t, !strings.contains(fake_ids(f), "m1"), fake_ids(f))
	testing.expect_value(t, len(d.given_up), 0)
	key_drop(&d.backoff, "w-1") // as after RETRY_BACKOFF
	tick(d)
	testing.expect_value(t, len(fj_fake.runners), 1) // the job has another machine

	// Nothing got through: the machine is still a warm one, and a later job has it.
	d, f, fj_fake = fake_daemon("losttags2", 1)
	tick(d)
	f.fail_tags = true
	append(&fj_fake.jobs, Fj_Job{id = 13, repo_id = 5, handle = "W-2", runs_on = {"linux"}, status = "waiting"})
	quiet_tick(d)
	f.fail_tags = false
	key_drop(&d.backoff, "w-2")
	key_drop(&d.handed_out, "fk/m1") // as after HANDED_OUT_HOLD
	tick(d)
	testing.expect(t, strings.contains(f.machines[0].tags, "w-2") && f.machines[0].id == "m1", f.machines[0].tags)
	tick(d)
	testing.expect_value(t, f.machines[0].id, "m1") // it was given up with another runner
}

// A machine whose launch failed and that can't be destroyed goes as soon as it can.
@(test)
test_daemon_failed_launch_can_not_go :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("launchstays", 0)
	append(&fj_fake.jobs, Fj_Job{id = 12, repo_id = 5, handle = "L-1", runs_on = {"linux"}, status = "waiting"})
	f.fail_write, f.fail_stop, f.fail_destroy = "/run/orcjo/job.json", true, true
	quiet_tick(d)
	testing.expect(t, fake_ids(f) == "m1" && f.machines[0].status == "running")
	f.fail_write, f.fail_stop, f.fail_destroy = "", false, false
	tick(d)
	testing.expect_value(t, fake_ids(f), "")
}

// A machine that can't be destroyed keeps its place in the pool, is shown, and ends only once.
@(test)
test_daemon_machine_can_not_go :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("stays", 0)
	d.shared = shared_make(d.cfg)
	d.cfg.pools[0].max = 1
	db := memory_history(t, d)
	append(&f.machines, Fake_Machine{id = "m1", tags = vm_tags("lin", "old-1", 7, 11, 5, "tpl", 0, context.allocator), status = "running"})
	f.next = 1
	f.uptime = 4000 // past max_lifetime
	f.fail_destroy = true
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "OLD-1", runs_on = {"linux"}, status = "running"})
	append(&fj_fake.jobs, Fj_Job{id = 12, repo_id = 5, handle = "NEW-1", runs_on = {"linux"}, status = "waiting"})
	for _ in 0 ..< 4 {
		quiet_tick(d)
		testing.expect_value(t, fake_ids(f), "m1") // max = 1
		testing.expect_value(t, len(d.shared.cur.machines), 1)
	}
	f.fail_destroy = false
	f.uptime = 1
	ordered_remove(&fj_fake.jobs, 0)
	tick(d)
	testing.expect_value(t, fake_ids(f), "m2") // now the job has its place
	testing.expect_value(t, d.history.metrics.pools[0].removed[.Max_Lifetime], 1)
	testing.expect_value(t, d.history.metrics.pools[0].removed[.Finished], 0) // though it was off after the first try
	n, _ := db_int(db, "SELECT count(*) FROM jobs WHERE handle = 'old-1' AND ended <> 0 AND end_reason NOT LIKE 'finished%'")
	testing.expect_value(t, n, 1)

	// So do a warm machine and a kept one.
	for tags, i in ([]string{warm_tags("lin", "older"), kept_tags("lin", "abc-1", 10, 5, "tpl", time.time_to_unix(time.now()) - 5)}) {
		d, f, fj_fake = fake_daemon(fmt.tprintf("stays-%d", i), 0)
		d.shared = shared_make(d.cfg)
		d.cfg.pools[0].max = 1
		d.cfg.pools[0].keep_failed = 600
		append(&f.machines, Fake_Machine{id = "m1", tags = strings.clone(tags), status = "stopped"})
		f.next = 1
		f.fail_destroy = true
		append(&fj_fake.jobs, Fj_Job{id = 12, repo_id = 5, handle = "NEW-1", runs_on = {"linux"}, status = "waiting"})
		context.logger = log.nil_logger()
		run_tick(d) // without free_all: tags is in the temp allocator
		run_tick(d)
		wait_for_launches(d)
		testing.expect_value(t, fake_ids(f), "m1")
		testing.expect_value(t, len(d.shared.cur.machines), 1)
		f.fail_destroy = false
		run_tick(d)
		run_tick(d)
		wait_for_launches(d)
		testing.expect_value(t, fake_ids(f), "m2")
	}
}

// Someone removes a machine while its last words are read, or while it can't be destroyed: that is
// done later, not forgotten.
@(test)
test_daemon_removal_waits_for_machine :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, f, fj_fake := fake_daemon("removewaits", 0)
	d.shared = shared_make(d.cfg)
	d.cfg.pools[0].keep_failed = 600
	d.cfg.pools[0].assign_timeout = 0
	memory_history(t, d) // without it, no last words are read
	append(&f.machines, Fake_Machine{id = "m1", tags = vm_tags("lin", "abc-1", 7, 11, 5, "tpl", 0, context.allocator), status = "running"})
	f.next = 1
	append(&fj_fake.jobs, Fj_Job{id = 11, repo_id = 5, handle = "ABC-1", runs_on = {"linux"}, status = "waiting"})
	sync.atomic_store(&f.hold_logs, true)
	run_tick(d)
	free_all(context.temp_allocator)
	testing.expect_value(t, len(d.leaving), 1)
	removal_ask(d.shared, "fk/m1", "abc-1", "jo")
	run_tick(d)
	free_all(context.temp_allocator)
	testing.expect_value(t, len(d.shared.removals), 1)
	clear(&fj_fake.jobs)
	sync.atomic_store(&f.hold_logs, false)
	wait_for_launches(d)
	testing.expect(t, "fk/m1" in d.kept) // its pool keeps failed ones
	f.fail_destroy = true
	quiet_tick(d)
	testing.expect_value(t, len(d.shared.removals), 1)
	f.fail_destroy = false
	tick(d)
	testing.expect_value(t, fake_ids(f), "")
	testing.expect_value(t, len(d.shared.removals), 0)
}

// What happened while the database could not be written is written later, in order.
@(test)
test_daemon_history_catches_up :: proc(t: ^testing.T) {
	context.allocator = runtime.heap_allocator()
	d, _, _ := fake_daemon("catchup", 0)
	db := memory_history(t, d)
	record(d, Build_Started{handle = "aa", definition = "lin", provider = "fk"})
	testing.expect_value(t, write_events(d.history), "")
	testing.expect_value(t, db_exec(db, "PRAGMA query_only = ON"), "") // as if the disk were full
	record(d, Launch_Started{job = Fj_Job{id = 1, repo_id = 5, handle = "H-1", runs_on = {"a", "b"}}, pool = "lin", provider = "fk"})
	record(d, Delivered{handle = "h-1", pool = "lin", machine = "m1"})
	record(d, Build_Output{handle = "aa", text = "one "})
	testing.expect(t, write_events(d.history) != "")
	record(d, Build_Output{handle = "aa", text = "two"})
	record(d, Build_Ended{handle = "aa", template = "t1", result = .Ok})
	record(d, Ended{vm = Owned_Vm{id = "m1", pool = "lin", handle = "h-1"}, kind = .Finished, reason = "finished"})
	testing.expect(t, write_events(d.history) != "")
	testing.expect_value(t, db_exec(db, "PRAGMA query_only = OFF"), "")
	testing.expect_value(t, write_events(d.history), "")
	n, err := db_int(db, "SELECT count(*) FROM builds WHERE handle = 'aa' AND ended <> 0 AND result = 'ok' AND template = 't1' AND log = 'one two'")
	testing.expect_value(t, err, "")
	testing.expect_value(t, n, 1)
	n, err = db_int(db, "SELECT count(*) FROM jobs WHERE handle = 'h-1' AND labels = 'a b' AND delivered <> 0 AND ended <> 0 AND provider = 'fk'")
	testing.expect_value(t, err, "")
	testing.expect_value(t, n, 1)
	testing.expect_value(t, len(d.history.batch.events), 0)

	// The launch frees its node before the event is written.
	record(d, Launch_Started{job = Fj_Job{id = 2, repo_id = 5, handle = "H-2", runs_on = {"a"}}, pool = "lin", provider = "fk"})
	node := strings.clone("pve3")
	record(d, Delivered{handle = "h-2", pool = "lin", machine = "m2", node = node})
	(transmute([]u8)node)[0] = 'X'
	testing.expect_value(t, write_events(d.history), "")
	n, _ = db_int(db, "SELECT count(*) FROM jobs WHERE handle = 'h-2' AND node = 'pve3'")
	testing.expect_value(t, n, 1)

	// It does not keep them without end.
	db_exec(db, "PRAGMA query_only = ON")
	big := make([]u8, UNSAVED_MAX + 1)
	record(d, Build_Output{handle = "aa", text = string(big)})
	{
		context.logger = log.nil_logger()
		testing.expect(t, write_events(d.history) != "")
	}
	testing.expect_value(t, len(d.history.batch.events), 0)
}
