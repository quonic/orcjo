package orcjo

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"

@(test)
test_job_times :: proc(t: ^testing.T) {
	started, stopped := job_times(Fj_Job{})
	testing.expect(t, started == 0 && stopped == 0)
	started, stopped = job_times(Fj_Job{steps = {{"0001-01-01T00:00:00Z", "nonsense"}, {"2026-12-16T20:37:57Z", "2026-12-16T20:37:56Z"}, {"2026-12-16T20:37:56Z", "2026-12-16T14:40:00-06:00"}}})
	testing.expect_value(t, stopped - started, 124)
}

@(test)
test_zone :: proc(t: ^testing.T) {
	z: Zone
	defer zone_use(&z, "")
	testing.expect_value(t, local(z, 1_797_475_076), 1_797_475_076)
	zone_use(&z, "America/Chicago")
	if z.region == nil {
		return // no zoneinfo on this machine
	}
	testing.expect_value(t, local(z, 1_797_475_076), 1_797_475_076 - 6 * 3600) // December 2026
	testing.expect_value(t, local(z, 1_783_000_000), 1_783_000_000 - 5 * 3600) // July 2026, summer time
	for bad in ([]string{"../../etc/passwd", "/etc/localtime", "Nowhere/Town", "America", "a b", "x\x00"}) {
		zone_use(&z, bad)
		testing.expectf(t, z.region == nil, "%q is no zone", bad)
	}
}

@(test)
test_percentile :: proc(t: ^testing.T) {
	testing.expect_value(t, percentile(nil, 50), 0)
	testing.expect_value(t, percentile({7}, 95), 7)
	list := [?]i64{40, 10, 30, 20}
	testing.expect_value(t, percentile(list[:], 50), 20)
	testing.expect_value(t, percentile(list[:], 95), 40)
}

@(test)
test_chart_steps :: proc(t: ^testing.T) {
	for c in ([][3]int{{0, 1, 1}, {1, 1, 1}, {5, 5, 1}, {6, 6, 2}, {11, 15, 5}, {26, 30, 10}, {101, 150, 50}, {1234, 1500, 500}}) {
		top, step := chart_steps(c[0])
		testing.expectf(t, top == c[1] && step == c[2], "%d: want %d by %d, got %d by %d", c[0], c[1], c[2], top, step)
	}
}

@(test)
test_busiest :: proc(t: ^testing.T) {
	out: [4]int
	// One from before the start that goes on, one that ends as another begins, one in the last span.
	busiest({{0, 0}, {105, 110}, {110, 115}, {112, 120}, {131, 139}}, 100, 10, out[:])
	testing.expect_value(t, out, [4]int{2, 3, 1, 2})
	busiest(nil, 100, 10, out[:])
	testing.expect_value(t, out, [4]int{})
}

@(test)
test_token_matches :: proc(t: ^testing.T) {
	testing.expect(t, token_matches("Bearer abc", "abc"))
	testing.expect(t, token_matches("bearer abc", "abc"))
	for bad in ([]string{"", "Bearer", "Bearer ", "Bearer ab", "Bearer abcd", "Basic abc", "abc"}) {
		testing.expectf(t, !token_matches(bad, "abc"), "%q", bad)
	}
	testing.expect(t, !token_matches("Bearer ", ""))
}

@(private = "file")
NOW :: i64(1_797_475_076)

@(private = "file")
add_job :: proc(t: ^testing.T, db: Db, n: int, result, pool, name: string, ended: i64, loc := #caller_location) {
	_, err := db_run(
		db,
		`INSERT INTO jobs (handle, job_id, repo_id, name, url, labels, pool, provider, warm, seen, launched, delivered, ended, result, started, stopped, end_reason)
		VALUES (?, ?, 1, ?, 'https://git.example.com/j', 'a <b>', ?, 'pve', 0, ?, ?, ?, ?, ?, ?, ?, 'finished <off>')`,
		fmt.tprintf("h%d", n), i64(n), name, pool, ended - 100, ended - 90, ended - 70, ended, result, ended - 65, ended - 5,
	)
	testing.expect_value(t, err, "", loc = loc)
}

@(test)
test_history_pages :: proc(t: ^testing.T) {
	db, err := db_open(":memory:")
	testing.expect_value(t, err, "")
	defer db_close(&db)
	has :: proc(t: ^testing.T, page, want: string, loc := #caller_location) {
		testing.expectf(t, strings.contains(page, want), "%q is not in:\n%s", want, page, loc = loc)
	}

	// Nothing yet.
	page: Page
	page, err = jobs_view(db, {}, {}, NOW)
	testing.expect_value(t, err, "")
	has(t, page.live, "No jobs yet")
	page, err = stats_view(db, "", {}, NOW)
	testing.expect_value(t, err, "")
	has(t, page.live, "No jobs in this time")

	_, err = db_run(db, "INSERT INTO repos VALUES (1, 'acme/<app>')")
	for i in 0 ..< JOBS_PER_PAGE {
		add_job(t, db, i, "success" if i % 2 == 0 else "failure", "linux", "<script>x", NOW - i64(i))
	}
	add_job(t, db, 100, "cancelled", "win", "older", NOW - 3 * 86400)
	add_job(t, db, 101, "success", "win", "oldest", NOW - 40 * 86400)
	_, err = db_run(db, "INSERT INTO failures (at, handle, pool, stage, error) VALUES (?, 'h100', 'win', 'agent', 'no <answer>'), (?, '', 'win', 'clone', 'full')", NOW - 3 * 86400 - 80, NOW - 10)
	testing.expect_value(t, err, "")

	page, err = jobs_view(db, {}, {}, NOW)
	testing.expect_value(t, err, "")
	has(t, page.live, "Older jobs")
	testing.expect(t, !strings.contains(page.live, "oldest"))
	page, err = jobs_view(db, {page = 1}, {}, NOW)
	has(t, page.live, "oldest")
	has(t, page.live, "Newer jobs")
	testing.expect(t, !strings.contains(page.live, "Older jobs"))
	page, err = jobs_view(db, {result = "trouble", pool = "win", repo = "acme/<app>"}, {}, NOW)
	testing.expect_value(t, err, "")
	testing.expect(t, strings.contains(page.live, "older") && !strings.contains(page.live, "oldest"))
	has(t, page.path, "repo=acme%2F%3Capp%3E")
	page, err = jobs_view(db, {pool = "' OR 1=1 --"}, {}, NOW)
	has(t, page.live, "No jobs match")

	found: bool
	page, found, err = job_view(db, 51, {}, NOW)
	testing.expect(t, found && err == "", err)
	has(t, page.live, "A launch failed: waiting for the machine to boot")
	has(t, page.live, "no &lt;answer&gt;")
	has(t, page.live, "finished &lt;off&gt;")
	testing.expect(t, !strings.contains(page.live, "<pre"))
	_, err = db_run(db, "INSERT INTO machine_logs (at, handle, pool, machine, why, log, error) VALUES (?1, 'h100', 'win', 'pve/<7>', 'gone <1>', '</pre><script>x', ''), (?1, 'h100', 'win', 'pve/8', 'gone 2', '', 'no <agent>')", NOW)
	testing.expect_value(t, err, "")
	page, found, err = job_view(db, 51, {}, NOW)
	testing.expect(t, found && err == "", err)
	has(t, page.live, "What the failed machines wrote")
	has(t, page.live, "<b>pve/&lt;7&gt;</b>")
	has(t, page.live, "gone &lt;1&gt;")
	has(t, page.live, "&lt;/pre&gt;&lt;script&gt;x</pre>")
	has(t, page.live, "could not be read: no &lt;agent&gt;.")
	_, found, err = job_view(db, 999, {}, NOW)
	testing.expect(t, !found && err == "")

	page, err = stats_view(db, "7d", {}, NOW)
	testing.expect_value(t, err, "")
	has(t, page.live, "<dt>Jobs ended</dt><dd>51<")
	has(t, page.live, "<dt>Succeeded</dt><dd>50%<")
	has(t, page.live, "<dt>Wait for a machine</dt><dd>30 s<")
	has(t, page.live, "<dt>Failed launches</dt><dd>2<")
	has(t, page.live, "Warm machine")
	has(t, page.live, "<td>25</td><td>25</td><td>0</td>") // today
	for range in ([]string{"24h", "7d", "30d", "90d", "x"}) {
		page, err = stats_view(db, range, {}, NOW)
		testing.expect_value(t, err, "")
		testing.expect(t, !strings.contains(page.live, "<script") && !strings.contains(page.live, "<app>") && !strings.contains(page.live, "style="))
	}
	page, err = stats_view(db, "90d", {}, NOW)
	has(t, page.live, "<dt>Jobs ended</dt><dd>52<")
}

@(test)
test_gauges :: proc(t: ^testing.T) {
	s := Shared_Snapshot{started = time.unix(100, 0)}
	b := strings.builder_make(context.temp_allocator)
	write_gauges(&b, &s) // before the first poll
	testing.expect(t, !strings.contains(strings.to_string(b), "orcjo_last_poll"))
	cur := Snapshot{at = time.unix(200, 0), forgejo_checked = true, providers = {{name = "pve"}, {name = "box", err = "down"}}, pools = {{name = "lin", provider_ok = true, max = 4, jobs = 2}, {name = "pod", max = 1}}}
	s.cur = &cur
	write_gauges(&b, &s)
	text := strings.to_string(b)
	for want in ([]string{"orcjo_last_poll_time_seconds 200\n", `orcjo_provider_up{provider="box"} 0`, `orcjo_machines{pool="lin",state="job"} 2`, `orcjo_pool_slots{pool="pod"} 1`, `orcjo_jobs_waiting{state="waiting"} 0`, "orcjo_last_job_list_time_seconds 0\n"}) {
		testing.expectf(t, strings.contains(text, want), "%q is not in:\n%s", want, text)
	}
	testing.expect(t, !strings.contains(text, `orcjo_machines{pool="pod"`), "a provider that is down tells nothing")
}
