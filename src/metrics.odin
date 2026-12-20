package orcjo

// Numbers for a monitoring system, in Prometheus' text format (/metrics). Counters start at 0 when
// OrcJo starts, as Prometheus expects. What OrcJo has in hand right now comes from the snapshot.

import "core:fmt"
import "core:strings"
import "core:time"

@(rodata)
seconds_buckets := [?]f64{1, 2.5, 5, 10, 20, 30, 45, 60, 90, 120, 180, 300, 600, 1800, 3600}

Histogram :: struct {
	buckets: [len(seconds_buckets)]i64, // not cumulative; a value above the last is only in count
	count:   i64,
	sum:     f64,
}

Job_Result :: enum {
	Success,
	Failure,
	Cancelled,
	Skipped,
}

@(rodata)
job_result_names := [Job_Result]string {
	.Success   = "success",
	.Failure   = "failure",
	.Cancelled = "cancelled",
	.Skipped   = "skipped",
}

Pool_Metrics :: struct {
	launches:      i64,
	failures:      [Launch_Stage]i64,
	warm_failures: [Launch_Stage]i64,
	removed:       [End_Kind]i64,
	results:       [Job_Result]i64,
	queue:         Histogram, // first seen waiting -> launch
	cold, warm:    Histogram, // launch -> delivered, with a new machine and with a warm one
}

// Metrics are guarded by History.mu.
Metrics :: struct {
	names:   []string, // of the pools; the config's
	pools:   []Pool_Metrics,
	orphans: i64,
}

metrics_make :: proc(pools: []Pool) -> (m: Metrics) {
	m.names = make([]string, len(pools))
	m.pools = make([]Pool_Metrics, len(pools))
	for p, i in pools {
		m.names[i] = p.name
	}
	return
}

metrics_delete :: proc(m: ^Metrics) {
	delete(m.names)
	delete(m.pools)
}

// metrics_pool is nil for a pool that is no longer configured.
@(private = "file")
metrics_pool :: proc(m: ^Metrics, name: string) -> ^Pool_Metrics {
	for n, i in m.names {
		if n == name {
			return &m.pools[i]
		}
	}
	return nil
}

@(private = "file")
observe :: proc(h: ^Histogram, v: f64) {
	for limit, i in seconds_buckets {
		if v <= limit {
			h.buckets[i] += 1
			break
		}
	}
	h.count += 1
	h.sum += v
}

metrics_count :: proc(m: ^Metrics, what: Event_Kind, now: time.Time) {
	switch v in what {
	case Launch_Started:
		if p := metrics_pool(m, v.pool); p != nil {
			p.launches += 1
			if v.seen != {} {
				observe(&p.queue, time.duration_seconds(time.diff(v.seen, now)))
			}
		}
	case Delivered:
		if p := metrics_pool(m, v.pool); p != nil {
			observe(&p.warm if v.warm else &p.cold, time.duration_seconds(v.took))
		}
	case Launch_Failed:
		if p := metrics_pool(m, v.pool); p != nil {
			if v.handle == "" {
				p.warm_failures[v.stage] += 1
			} else {
				p.failures[v.stage] += 1
			}
		}
	case Ended:
		if p := metrics_pool(m, v.vm.pool); p != nil {
			p.removed[v.kind] += 1
		}
	case Orphan_Deleted:
		m.orphans += 1
	case Repo_Named, Build_Started, Build_Output, Build_Ended, Machine_Log:
	}
}

metrics_result :: proc(m: ^Metrics, pool, result: string) {
	p := metrics_pool(m, pool)
	if p == nil {
		return
	}
	for name, r in job_result_names {
		if name == result {
			p.results[r] += 1
		}
	}
}

// write_counters writes what OrcJo has counted. The caller holds History.mu.
write_counters :: proc(b: ^strings.Builder, m: ^Metrics) {
	head(b, "orcjo_launches_total", "counter", "Launches of a machine for a job.")
	for p, i in m.pools {
		fmt.sbprintfln(b, `orcjo_launches_total{{pool="%s"}} %d`, m.names[i], p.launches)
	}
	head(b, "orcjo_launch_failures_total", "counter", "Launches for a job that failed, by the step that failed.")
	for p, i in m.pools {
		for n, stage in p.failures {
			fmt.sbprintfln(b, `orcjo_launch_failures_total{{pool="%s",stage="%s"}} %d`, m.names[i], launch_stage_names[stage], n)
		}
	}
	head(b, "orcjo_warm_failures_total", "counter", "Warm machines that could not be made, by the step that failed.")
	for p, i in m.pools {
		for stage in ([?]Launch_Stage{.Clone, .Start}) {
			fmt.sbprintfln(b, `orcjo_warm_failures_total{{pool="%s",stage="%s"}} %d`, m.names[i], launch_stage_names[stage], p.warm_failures[stage])
		}
	}
	head(b, "orcjo_machines_removed_total", "counter", "Job machines removed, by reason.")
	for p, i in m.pools {
		for n, kind in p.removed {
			if kind != .None && kind != .Pool_Gone { // a pool that is gone has no counters
				fmt.sbprintfln(b, `orcjo_machines_removed_total{{pool="%s",reason="%s"}} %d`, m.names[i], end_kind_names[kind], n)
			}
		}
	}
	head(b, "orcjo_jobs_total", "counter", "Jobs that ended, by their result in Forgejo.")
	for p, i in m.pools {
		for n, r in p.results {
			fmt.sbprintfln(b, `orcjo_jobs_total{{pool="%s",result="%s"}} %d`, m.names[i], job_result_names[r], n)
		}
	}
	head(b, "orcjo_orphan_runners_deleted_total", "counter", "Runners deleted from Forgejo because no machine or launch had them.")
	fmt.sbprintfln(b, "orcjo_orphan_runners_deleted_total %d", m.orphans)

	head(b, "orcjo_queue_seconds", "histogram", "From when OrcJo first saw a job waiting to the launch of its machine.")
	for &p, i in m.pools {
		write_histogram(b, "orcjo_queue_seconds", fmt.tprintf(`pool="%s"`, m.names[i]), &p.queue)
	}
	head(b, "orcjo_launch_seconds", "histogram", "From the launch of a machine to the job's delivery to it.")
	for &p, i in m.pools {
		write_histogram(b, "orcjo_launch_seconds", fmt.tprintf(`pool="%s",warm="false"`, m.names[i]), &p.cold)
		write_histogram(b, "orcjo_launch_seconds", fmt.tprintf(`pool="%s",warm="true"`, m.names[i]), &p.warm)
	}
}

@(private = "file")
write_histogram :: proc(b: ^strings.Builder, name, labels: string, h: ^Histogram) {
	total: i64
	for limit, i in seconds_buckets {
		total += h.buckets[i]
		fmt.sbprintfln(b, `%s_bucket{{%s,le="%v"}} %d`, name, labels, limit, total)
	}
	fmt.sbprintfln(b, `%s_bucket{{%s,le="+Inf"}} %d`, name, labels, h.count)
	fmt.sbprintfln(b, "%s_sum{{%s}} %.3f", name, labels, h.sum)
	fmt.sbprintfln(b, "%s_count{{%s}} %d", name, labels, h.count)
}

@(private = "file")
head :: proc(b: ^strings.Builder, name, type, help: string) {
	fmt.sbprintfln(b, "# HELP %s %s\n# TYPE %s %s", name, help, name, type)
}

// write_gauges writes the state as of the last poll. The caller holds Shared_Snapshot.mu.
write_gauges :: proc(b: ^strings.Builder, s: ^Shared_Snapshot) {
	gauge :: proc(b: ^strings.Builder, name, help: string) {
		head(b, name, "gauge", help)
	}
	gauge(b, "orcjo_start_time_seconds", "When OrcJo started, as a unix time.")
	fmt.sbprintfln(b, "orcjo_start_time_seconds %d", time.time_to_unix(s.started))
	gauge(b, "orcjo_build_info", "The version of OrcJo. Always 1.")
	fmt.sbprintfln(b, `orcjo_build_info{{version="%s"}} 1`, VERSION)
	cur := s.cur
	if cur == nil {
		return
	}
	gauge(b, "orcjo_last_poll_time_seconds", "When the last poll ended, whether it worked or not, as a unix time.")
	fmt.sbprintfln(b, "orcjo_last_poll_time_seconds %d", time.time_to_unix(cur.at))
	gauge(b, "orcjo_last_poll_duration_seconds", "How long the last poll took.")
	fmt.sbprintfln(b, "orcjo_last_poll_duration_seconds %.3f", time.duration_seconds(cur.took))
	gauge(b, "orcjo_last_job_list_time_seconds", "When Forgejo last listed the waiting jobs, as a unix time; 0 if it never has.")
	fmt.sbprintfln(b, "orcjo_last_job_list_time_seconds %d", time.time_to_unix(cur.forgejo_ok_at) if cur.forgejo_ok_at != {} else 0)
	gauge(b, "orcjo_provider_up", "Whether the provider answered in the last poll.")
	for p in cur.providers {
		fmt.sbprintfln(b, `orcjo_provider_up{{provider="%s"}} %d`, p.name, int(p.err == ""))
	}
	if cur.forgejo_checked && cur.forgejo_err == "" {
		waiting: [Job_State]int
		for j in cur.jobs {
			waiting[j.state] += 1
		}
		waiting[.Unserved] += cur.jobs_left_out
		gauge(b, "orcjo_jobs_waiting", "Jobs no runner has taken yet. starting: a machine is on its way; retrying: the last launch failed; unserved: no pool can run it.")
		fmt.sbprintfln(b, "orcjo_jobs_waiting{{state=\"waiting\"}} %d\norcjo_jobs_waiting{{state=\"starting\"}} %d\norcjo_jobs_waiting{{state=\"retrying\"}} %d\norcjo_jobs_waiting{{state=\"unserved\"}} %d", waiting[.Waiting], waiting[.Starting], waiting[.Retrying], waiting[.Unserved])
	}
	gauge(b, "orcjo_pool_slots", "The pool's max.")
	for p in cur.pools {
		fmt.sbprintfln(b, `orcjo_pool_slots{{pool="%s"}} %d`, p.name, p.max)
	}
	gauge(b, "orcjo_pool_paused", "Whether someone paused the pool in the web interface.")
	for p in cur.pools {
		fmt.sbprintfln(b, `orcjo_pool_paused{{pool="%s"}} %d`, p.name, int(p.name in s.paused))
	}
	// Not known while the provider is down: better no number than a wrong one.
	gauge(b, "orcjo_machines", "Machines, by what they are doing. starting includes the launches in flight.")
	for p in cur.pools {
		if p.provider_ok {
			fmt.sbprintfln(b, "orcjo_machines{{pool=\"%s\",state=\"job\"}} %d\norcjo_machines{{pool=\"%s\",state=\"starting\"}} %d\norcjo_machines{{pool=\"%s\",state=\"warm\"}} %d\norcjo_machines{{pool=\"%s\",state=\"kept\"}} %d", p.name, p.jobs, p.name, p.starting, p.name, p.warm, p.name, p.kept)
		}
	}
}
