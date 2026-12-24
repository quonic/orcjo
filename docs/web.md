# Web interface

OrcJo can serve a small web interface:

- **Overview**: what needs attention, how full each pool is, which jobs wait and
  [why](#why-a-job-waits), and whether Forgejo and each provider answer. Administrators can [pause](#pausing-a-pool-and-removing-a-machine) a pool here.
- **Machines**: every job machine and warm machine, what it is doing and for how long.
  Administrators can [remove](#pausing-a-pool-and-removing-a-machine) one.
- **Templates**: what the machines are made from: when each template was built and for which
  definition, which pools use it, how many machines are made from it, and which ones a newer build
  has replaced. For the templates OrcJo builds itself: when the next build is due, every build with its
  log and, for administrators, a button to build one now. See [below](#building-templates).
- **Jobs**: every job OrcJo launched a machine for, how it ended, and how long it waited, launched
  and ran. A job's own page tells what happened when, with the error of each launch that failed.
- **Statistics**: the last 24 hours, 7, 30 or 90 days: jobs by result, the most jobs at once (is a
  pool's `max` large enough?), typical waiting and launch times per pool, machine time per
  repository, and the latest launches that failed.
- **Configuration**: change pools, providers and the rest of `orcjo.ini`. See
  [below](#changing-the-configuration). Only for administrators.

All but Statistics and the forms refresh themselves every five seconds. They show what OrcJo saw in
its last poll, or its own database, so looking at them costs Forgejo and the providers nothing.
Times are in the browser's time zone.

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
| `forgejo_client_id` and the other `forgejo_` keys | [Signing in with Forgejo](#signing-in-with-forgejo) |

OrcJo's own server has no TLS. If `listen` is not a loopback address, passwords cross the network
in the clear, and OrcJo warns about it in its log.

## Accounts

An account is an administrator's or a viewer's. The one that the setup page makes is an
administrator's. Administrators add the others under **Accounts** in the menu at the upper right, and
can change what one may do, give it a new password or remove it. OrcJo asks for your own password each
time. Nobody can change their own account there, so there is always an administrator left.

What an account may do is looked at on each request, so a change or a removal counts at once. A new
password signs the account out everywhere. Builds, pauses and versions of the configuration keep the
name of who made them, also when the account is gone: don't give that name to someone else.

- An **administrator** can do everything, also change the configuration.
- A **viewer** sees the Overview, Machines, Templates, Jobs and Statistics pages and `/metrics`, and
  can change nothing but their own password.

**What a viewer sees** is not limited to what they can see in Forgejo. It is the name of every
repository and job that OrcJo runs or that waits for its pools, private ones too, who asked for a
build or paused a pool, the log of each template build, and the last lines that a machine wrote when
it failed. Also the names of pools, providers, nodes and templates, and the error messages of Forgejo
and the providers, which can name hosts of yours. Give an account only to people who may know all that.

If nobody knows an administrator's password any more, see [Lost password](#lost-password).

### Signing in with Forgejo

People can use their Forgejo account instead of one of OrcJo's own:

1. In Forgejo, make an OAuth2 application: in the settings of a user or an organization, or for the
   whole instance under Site administration, always under **Applications**. The redirect URI is OrcJo's
   `url` with `/login/forgejo/callback` after it, such as
   `https://orcjo.example.com/login/forgejo/callback`. Leave "Confidential client" on.
2. Put the client secret that Forgejo shows in OrcJo's environment file, and restart OrcJo.
3. Say in `orcjo.ini` who may sign in:

   ```ini
   [web]
   url = https://orcjo.example.com/
   forgejo_client_id = 3df565cc-5e1c-4429-bc33-fc7b1b3e19bf
   forgejo_client_secret_env = FORGEJO_CLIENT_SECRET
   forgejo_admins = jim, acme:owners
   forgejo_viewers = acme
   ```

| Key | Meaning |
|---|---|
| `forgejo_client_id` | The application's client ID. With it, the sign-in page has a button for Forgejo |
| `forgejo_client_secret_env`, `forgejo_client_secret_file` | The environment variable or file with its secret |
| `forgejo_admins` | Who is an administrator here: users, organizations, or teams as `ORG:TEAM`, with commas between |
| `forgejo_viewers` | Who is a viewer: the same, or `*` for everyone with an account in Forgejo |

- `[forgejo] url` must be an address that people's browsers reach too: they are sent there.
- OrcJo looks at names and teams when someone signs in, which is at least once a day. If someone leaves
  a team, they keep what they had here until then. To end it at once, remove their account under
  **Accounts**. A change of the settings above ends every session that began with Forgejo.
- Names count, not who is behind them. If you list a user and that account is deleted or renamed in
  Forgejo, someone else may take the name: take it out of the list. A team is safer.
- Where OrcJo asks for your password before a change, it asks these people to have signed in within the
  last 10 minutes. That is less than a password: a browser that is still signed in to Forgejo signs in
  here again without a question. Lock your screen.
- OrcJo asks Forgejo who someone is and forgets Forgejo's token right away. It has no password of theirs:
  second factors and locked accounts are Forgejo's business.
- Accounts of OrcJo's own still work. Keep one administrator's: you need it when Forgejo is down.

## Why a job waits

The Overview page lists the jobs in the pools' scopes that no runner has taken, at most 100, with the
reason for each pool that could run them: the pool is full or paused, the job's repository has
all the machines that the pool lets one have (`repo_max`), its provider does not answer, the machine
does not fit in the memory OrcJo may use there (`max_memory`),
it does not take jobs of that repository, or no node that is online has a template for it. After a
failed launch it shows the error, and OrcJo tries again after a minute. A machine that switches itself
off without taking its job is a failed launch too.

When a pool's machines start but don't get to work on their jobs, twice in a row, the pool makes no
new ones for a minute, then for two, and so on up to 15 minutes, until a job runs there again. Its jobs
go to other pools that can run them, or wait. Restart OrcJo to try at once.

**No pool** means that no pool in the job's scope has all the labels in its `runs-on`, and names the
labels that are missing. Usually that is a typing mistake in the workflow, or a pool that lacks a
label. Jobs for other runners of yours are listed this way too, if no pool has their labels, until
one of those runners takes them. These jobs are not in the number of waiting jobs at the top.

With a pool of global scope, that list has waiting jobs of every repository in Forgejo, private ones
too, with their names. Everyone with an account in OrcJo sees them.

## Pausing a pool and removing a machine

**Pause** a pool on the Overview page before you rebuild its templates or work on its host. From the
next poll on it gets no jobs, and its warm machines are removed. Jobs that are running go on. A
waiting job goes to another pool with its labels, if there is one; otherwise it waits until you
resume the pool. A pause lasts until someone ends it, also over restarts of OrcJo. It is kept in the
web interface's database: if you turn the web interface off, nothing is paused.

**Remove** a machine on the Machines page if it hangs. OrcJo does so in its next poll:

- A job that is running is cut off and does not start again by itself. To only stop a job, cancel it
  in Forgejo instead: OrcJo then removes the machine by itself.
- If the machine had not started its job yet, the job gets a new machine.
- A warm machine is replaced, unless its pool is paused.
- A machine that failed and is kept for a look (`keep_failed`) goes before its time.

Machines that are still being made can't be removed: they get their job, or fail, by themselves
within `boot_timeout`.

## Building templates

OrcJo builds the templates that have a `[template.NAME]` section in the configuration: on their
schedule, and when you press **Build now** on the Templates page.
[Templates that OrcJo builds](providers.md#templates-that-orcjo-builds) has the settings and what a
provider needs for it. Add a section on the Configuration page, under "Templates OrcJo builds".

The Templates page shows for each definition and place the newest template, when the next build is
due, and whether a build runs or the last one failed. A build's page has its log, which grows while
it runs, and a button to **stop** it. A stopped build removes what it made.

A finished template is [tested](providers.md#templates-that-orcjo-builds) and then goes into use by
itself: the pools that name its definition make their next machine from it. To try a template with
jobs of your own first, build it under a definition that no pool names yet, and give it a pool with
a label of its own.

**Remove** an old template on the Templates page. Only templates that OrcJo's tags mark as built
for a definition can be removed there, and only while no pool uses them and no machine is made
from them. OrcJo removes the ones beyond a definition's `keep` by itself.

### Going back to the template before

If jobs fail since the last build of a template, press **Go back** next to it on the Templates page.
OrcJo sets it aside in its next poll, and the pools that name its definition make their next machines
from the one before. Warm machines are replaced, and jobs that are running go on. **Use again** takes
it back.

- It is there for the newest template of a definition, if there is an older one on the same node. How
  many older ones there are is up to the definition's `keep`.
- A pool that names a template by its id, not by its definition, is not affected.
- The schedule goes on from the last build, the one you set aside, so the next build comes when it
  would have come anyway. That one goes into use when it is finished. If it would have the same
  fault, take `rebuild` out of the definition until that is mended.
- OrcJo removes the template that is set aside when there is a newer one in use. If you remove it
  yourself before that, its build no longer counts, and a template with a schedule is soon built again.

While a build runs or waits to start, the configuration can't be saved and OrcJo can't be
restarted from the web interface: a restart would end the build. The Configuration page then has a
button that stops the builds.

## Changing the configuration

`orcjo.ini` stays the only place the configuration is in. You can change it in the browser, by form
or as text, and on the server with any editor. A change in the browser goes like this:

1. A form changes only the lines it has to: your comments, order and spacing stay.
2. OrcJo checks the new file as it does at a start. With a mistake in it, it can't be saved.
3. You see the difference, and what follows from it: jobs that would be cut off, machines that would
   stay behind, a setting that does nothing because it is misspelled.
4. When you save it, OrcJo starts no new machines, waits for those it is making, and restarts. This
   takes a few seconds, or a few minutes if a machine was just being made. Running jobs go on: OrcJo
   finds their machines again.

Changes to anything but pools and `[orcjo]` need your password, because they can decide where OrcJo
sends its tokens and what its machines are made from.

The last 100 versions are in the database, and each can be compared with the file and brought back.
Changes made on the server are among them from the next start on, or the next change in the browser.
The version before the last change in the browser is also next to the file, as `orcjo.ini.old`. If a
change locked you out of the web interface, put it back on the server:

```sh
sudo cp /var/lib/orcjo/orcjo.ini.old /var/lib/orcjo/orcjo.ini && sudo systemctl restart orcjo
```

Tokens never go through the web interface: the configuration only has the names of environment
variables and files. Put a new provider's token in `/etc/orcjo/orcjo.env` on the server first and
run `systemctl restart orcjo`, so that OrcJo has it.

**What it needs.** OrcJo must be able to write to the directory of the file, and something must start
it again when it ends with exit code 75. The systemd unit takes care of both, with the file in
`/var/lib/orcjo`. Otherwise the pages only show the configuration, or tell you to restart OrcJo
yourself. If your file is still `/etc/orcjo/orcjo.ini`, as it was in earlier versions, move it there
and install the new unit:

```sh
sudo mv /etc/orcjo/orcjo.ini /var/lib/orcjo/ && sudo chown --reference=/var/lib/orcjo/ /var/lib/orcjo/orcjo.ini
sudo install -m 0644 deploy/orcjo.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl restart orcjo
```

## Monitoring

To get a message when something needs attention, without a monitoring system, see
[notifications.md](notifications.md).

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
| `orcjo_machines_removed_total` | `pool`, `reason` | Job machines removed: `finished`, `cancelled`, `idle`, `not_taken`, `runner_gone`, `offline`, `max_lifetime`, `removed` (in the web interface) |
| `orcjo_jobs_total` | `pool`, `result` | Jobs that ended: `success`, `failure`, `cancelled`, `skipped` |
| `orcjo_orphan_runners_deleted_total` | | Runners deleted because nothing used them |
| `orcjo_queue_seconds` | `pool` | Histogram: first seen waiting until the launch |
| `orcjo_launch_seconds` | `pool`, `warm` | Histogram: launch until the machine has the job |
| `orcjo_machines` | `pool`, `state` | Machines now: `job`, `starting`, `warm`, `kept` (failed, see `keep_failed`). Missing while the provider is down |
| `orcjo_pool_slots` | `pool` | The pool's `max` |
| `orcjo_pool_paused` | `pool` | 1 if someone paused it in the web interface |
| `orcjo_jobs_waiting` | `state` | Jobs no runner has taken: `waiting`, `starting`, `retrying`, and `unserved` (no pool can run it; perhaps another runner does). Select by `state`: a sum over all of them has other runners' jobs in it |
| `orcjo_provider_up` | `provider` | 1 if it answered in the last poll |
| `orcjo_last_job_list_time_seconds` | | When Forgejo last listed the waiting jobs |
| `orcjo_last_poll_time_seconds`, `orcjo_last_poll_duration_seconds` | | The last poll, whether it worked or not |
| `orcjo_build_info` | `version` | Always 1 |
| `orcjo_start_time_seconds` | | When OrcJo started. The counters start at 0 then |

Good things to be alerted about:

```
time() - orcjo_last_job_list_time_seconds > 300      # no jobs are being picked up
orcjo_provider_up == 0                               # for a few minutes
increase(orcjo_launch_failures_total[30m]) > 3
orcjo_pool_paused == 1                               # for a day: did someone forget it?
```

## Lost password

Put an empty file called `setup` in the data directory and restart OrcJo. The setup page opens once
more, with a new code in the log. Enter the same user name to give that account a new password. The
account is an administrator's afterwards, also if it was a viewer's. This makes or mends an
account of OrcJo's own; someone who signs in with Forgejo has their password there.

```sh
sudo touch /var/lib/orcjo/setup && sudo systemctl restart orcjo
```

## What is stored

`orcjo.db` is an SQLite database with the accounts, their sessions, the history of jobs and
the earlier versions of the configuration, and which pools are paused.
Passwords are there as Argon2id hashes, session tokens as SHA-256 hashes. OrcJo does not need it to
run jobs: without it, it still finds its machines, and you only lose the history and the earlier
configurations, and set up the web interface again.

The history has each job's name, repository, labels, pool, machine, times and result, and the error
of each launch that failed. The logs of the jobs stay in Forgejo. OrcJo asks Forgejo once for the
result of each job when its machine is gone, for which its token needs `read:repository`; without
it, results and run times stay unknown.

When a machine fails at its job (its launch fails once it runs, its runner never takes the job or
goes away, or it switches itself off first), OrcJo reads the end of what OrcJo's script and the
runner wrote there before it destroys the machine, and the job's page shows it. That is at most
8000 bytes, of the last 3 such machines of a job, and goes with the rest of the history after
`history_days`. Reading takes up to about a minute if the machine is in a bad way; it counts against its
pool's `max` until then. The log has no output of the job's steps, but a job can write to it, so
read it as you would a job's log. OrcJo replaces the runner's token and everything with 32 or more
hexadecimal digits in a row with "…". On Proxmox, OrcJo's token needs
`VM.GuestAgent.Unrestricted` for this; without it, the page says that the log could not be read.

Sessions end after 7 days without use, and after 30 days in any case. After 10 failed sign-ins from
one address within 15 minutes, OrcJo refuses more from it until the 15 minutes are over.

## How it is made

| File | What it does |
|---|---|
| `src/snapshot.odin` | Copies what each poll saw, for the pages to read |
| `src/web.odin` | Server, routes and request checks; the only file that uses `core:http/server` |
| `src/web_pages.odin` | The pages, as HTML |
| `src/web_history.odin`, `src/web_charts.odin` | The pages about the past, and their charts |
| `src/machine_log.odin` | What machines that failed wrote last |
| `src/keep.odin` | Keeping a machine that failed for a while |
| `src/actions.odin` | Pausing pools and removing machines |
| `src/template_trial.odin` | Testing a new template, and going back to the one before |
| `src/web_config.odin` | The Configuration pages |
| `src/config_edit.odin` | Changes, checks and saves `orcjo.ini`, and keeps its versions |
| `src/history.odin` | Writes down what happens to each job |
| `src/metrics.odin` | Counters, and `/metrics` |
| `src/auth.odin` | Accounts, sessions, setup |
| `src/web_accounts.odin` | The pages about accounts |
| `src/db.odin` | SQLite |
| `src/web/` | Style sheet, script, icon, and [htmx](https://htmx.org/) 4.0.2 (Zero-Clause BSD) |

Everything in `src/web/` is built into the program. There is no JavaScript build step.

If the web interface can't start, for example because its port is taken, OrcJo logs why and goes on
running jobs without it.
