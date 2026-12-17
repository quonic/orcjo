# Web interface

OrcJo can serve a small web interface for its administrators:

- **Overview**: what needs attention, how full each pool is, waiting jobs, and whether Forgejo and
  each provider answer.
- **Machines**: every job machine and warm machine, what it is doing and for how long.

- **Jobs**: every job OrcJo launched a machine for, how it ended, and how long it waited, launched
  and ran. A job's own page tells what happened when, with the error of each launch that failed.
- **Statistics**: the last 24 hours, 7, 30 or 90 days: jobs by result, the most jobs at once (is a
  pool's `max` large enough?), typical waiting and launch times per pool, machine time per
  repository, and the latest launches that failed.

All but Statistics refresh themselves every five seconds. They show what OrcJo saw in its last poll,
or its own database, so looking at them costs Forgejo and the providers nothing. Times are in the
browser's time zone.

## Setting it up

1. Add a `[web]` section to the config, then restart OrcJo:

   ```ini
   [web]
   listen = 127.0.0.1:8080
   url = https://orcjo.example.com/
   ```

2. Put a reverse proxy with TLS in front of it, on the same host. For nginx:

   ```nginx
   server {
       listen 443 ssl;
       server_name orcjo.example.com;
       ssl_certificate     /etc/ssl/orcjo.pem;
       ssl_certificate_key /etc/ssl/orcjo.key;
       location / {
           proxy_pass http://127.0.0.1:8080;
           proxy_set_header Host $host;
           proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
       }
   }
   ```

3. Open the address. OrcJo asks for a setup code, which it wrote to its log when it started:

   ```sh
   journalctl -u orcjo | grep "setup code"
   ```

   Enter it, and choose a user name and password. The setup page then closes.

| Key | Meaning |
|---|---|
| `listen` | Address and port. Required. Without the `[web]` section there is no web interface |
| `url` | What people open in the browser. With `https://`, the session cookie is only ever sent over https |
| `data_dir` | Where `orcjo.db` goes. The systemd unit sets it to `/var/lib/orcjo` |
| `history_days` | How long jobs stay in the history. Default 90 |
| `metrics_token_env`, `metrics_token_file` | The token that lets a monitoring system read `/metrics` |

OrcJo's own server has no TLS. If `listen` is not a loopback address, passwords cross the network
in the clear, and OrcJo warns about it in its log.

## Monitoring

`/metrics` has OrcJo's numbers in Prometheus' text format. Signed-in users can open it in the
browser. For Prometheus, make a token and name it in the `[web]` section:

```sh
head -c 32 /dev/urandom | base64 | sudo tee /etc/orcjo/metrics-token
```

```ini
metrics_token_file = /etc/orcjo/metrics-token
```

OrcJo must be able to read the file. Then, in `prometheus.yml`:

```yaml
scrape_configs:
  - job_name: orcjo
    scheme: https
    authorization:
      credentials_file: /etc/prometheus/orcjo-token
    static_configs:
      - targets: [orcjo.example.com]
```

| Metric | Labels | Meaning |
|---|---|---|
| `orcjo_launches_total` | `pool` | Launches of a machine for a job |
| `orcjo_launch_failures_total` | `pool`, `stage` | Those that failed, by step: `runner`, `assign` (a warm machine), `clone`, `start`, `agent`, `token`, `job.json` |
| `orcjo_warm_failures_total` | `pool`, `stage` | Warm machines that could not be made |
| `orcjo_machines_removed_total` | `pool`, `reason` | Job machines removed: `finished`, `cancelled`, `idle`, `not_taken`, `runner_gone`, `offline`, `max_lifetime` |
| `orcjo_jobs_total` | `pool`, `result` | Jobs that ended: `success`, `failure`, `cancelled`, `skipped` |
| `orcjo_orphan_runners_deleted_total` | | Runners deleted because nothing used them |
| `orcjo_queue_seconds` | `pool` | Histogram: first seen waiting until the launch |
| `orcjo_launch_seconds` | `pool`, `warm` | Histogram: launch until the machine has the job |
| `orcjo_machines` | `pool`, `state` | Machines now: `job`, `starting`, `warm`. Missing while the provider is down |
| `orcjo_pool_slots` | `pool` | The pool's `max` |
| `orcjo_jobs_waiting` | `state` | Jobs no runner has taken: `waiting`, `starting`, `retrying` |
| `orcjo_provider_up` | `provider` | 1 if it answered in the last poll |
| `orcjo_last_job_list_time_seconds` | | When Forgejo last listed the waiting jobs |
| `orcjo_last_poll_time_seconds`, `orcjo_last_poll_duration_seconds` | | The last poll, whether it worked or not |
| `orcjo_start_time_seconds` | | When OrcJo started. The counters start at 0 then |

Good things to be alerted about:

```
time() - orcjo_last_job_list_time_seconds > 300      # no jobs are being picked up
orcjo_provider_up == 0                               # for a few minutes
increase(orcjo_launch_failures_total[30m]) > 3
```

## Lost password

Put an empty file called `setup` in the data directory and restart OrcJo. The setup page opens once
more, with a new code in the log. Enter the same user name to give that account a new password.

```sh
sudo touch /var/lib/orcjo/setup && sudo systemctl restart orcjo
```

## What is stored

`orcjo.db` is an SQLite database with the accounts, their sessions and the history of jobs.
Passwords are there as Argon2id hashes, session tokens as SHA-256 hashes. OrcJo does not need it to
run jobs: without it, it still finds its machines, and you only lose the history and set up the web
interface again.

The history has each job's name, repository, labels, pool, machine, times and result, and the error
of each launch that failed. It has no logs: those stay in Forgejo. OrcJo asks Forgejo once for the
result of each job when its machine is gone, for which its token needs `read:repository`; without
it, results and run times stay unknown.

Sessions end after 7 days without use, and after 30 days in any case. After 10 failed sign-ins from
one address within 15 minutes, OrcJo refuses more from it until the 15 minutes are over.

## How it is made

| File | What it does |
|---|---|
| `src/snapshot.odin` | Copies what each poll saw, for the pages to read |
| `src/web.odin` | Server, routes and request checks; the only file that uses `core:http/server` |
| `src/web_pages.odin` | The pages, as HTML |
| `src/web_history.odin`, `src/web_charts.odin` | The pages about the past, and their charts |
| `src/history.odin` | Writes down what happens to each job |
| `src/metrics.odin` | Counters, and `/metrics` |
| `src/auth.odin` | Accounts, sessions, setup |
| `src/db.odin` | SQLite |
| `src/web/` | Style sheet, script, icon, and [htmx](https://htmx.org/) 4.0.2 (Zero-Clause BSD) |

Everything in `src/web/` is built into the program. There is no JavaScript build step.

If the web interface can't start, for example because its port is taken, OrcJo logs why and goes on
running jobs without it.
