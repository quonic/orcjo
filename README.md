# OrcJo

Forgejo runner orchestration for Proxmox, libvirt and Podman

OrcJo polls Forgejo for waiting Actions jobs. For each job it registers a single-use
(ephemeral) runner, clones a VM template on Proxmox VE or a libvirt host, and hands the clone
the runner token and job details through the QEMU guest agent. The VM runs that one job and
powers off, and OrcJo then destroys it. Linux templates (Ubuntu, Fedora and Arch) and Windows
Server 2025 templates are supported, and OrcJo can build them itself, on a schedule. What a Windows
template has for your jobs (Odin, Rust, Go, .NET or any winget package, for example) is up to
[a list](docs/providers.md#tool-lists).

Jobs of repositories you trust can also run in containers on a Podman host, which start in
under a second. [docs/providers.md](docs/providers.md) explains how to set up each provider and
how to add one.

[docs/research.md](docs/research.md) has the design research and spike results, as they were at the time.

To report a security bug, see [SECURITY.md](SECURITY.md). It also says what is yours to keep safe
when you run OrcJo, and what is the project's.

## Install

A [release](https://git.spyingwind.com/quonic/orcjo/releases) has a binary for Linux on x86-64, with
its checksum. It needs the system's libcurl and SQLite (Debian and Ubuntu: `libcurl4` and
`libsqlite3-0`) and glibc 2.34 or newer: RHEL 9, Ubuntu 22.04, Debian 12 or later. On Fedora and
RHEL it prints one line about libcurl's "version information" when it starts, which means nothing. To
install or update OrcJo on a server over SSH, from a checkout of the same version:

```sh
RELEASE=v0.1.0 deploy/install.sh USER@HOST orcjo.ini .env
```

Set `RELEASE_TOKEN` to a Forgejo token that can read it (`read:repository`). The script checks the
download against the release's checksum. That finds a damaged file,
not a forged release: both come from the same place.

`orcjo --version` says which version it is, and so do the log at each start and the foot of the web
interface's pages. The numbers follow [semantic versioning](https://semver.org/): before 1.0, a new
minor version may need a change to `orcjo.ini`, and its release notes say so.

## Build

Needs the [Odin](https://odin-lang.org/) compiler, `dev-2026-12a` or later, libcurl and SQLite (Fedora: `sqlite-devel`,
Debian and Ubuntu: `libsqlite3-dev`).

Older releases of Odin lack `core:http/server`, which the web interface uses. `deploy/install.sh`
uses the compiler that the environment variable `ODIN` names.

```sh
mkdir -p build
odin build src -o:speed -out:build/orcjo
odin test src            # unit tests
```

## Run

```sh
cp orcjo.example.ini orcjo.ini   # then edit
./build/orcjo -c orcjo.ini --env-file .env          # daemon
./build/orcjo -c orcjo.ini --env-file .env --once   # one poll, wait for its launches, exit
```

`--check` goes through the setup and changes nothing, so it can run while OrcJo works. It says what
is wrong before the first job finds out: the Forgejo token's rights, providers that don't answer,
templates and storages that are not there, rights the Proxmox token lacks. It ends with exit code 1
if something is:

```sh
./build/orcjo -c orcjo.ini --env-file .env --check
# on a server that deploy/install.sh set up:
sudo CREDENTIALS_DIRECTORY=/etc/orcjo orcjo -c /var/lib/orcjo/orcjo.ini --env-file /etc/orcjo/orcjo.env --check
```

Secrets come from environment variables or files named in the config, never from the config
itself. `deploy/orcjo.service` is a systemd unit, and `deploy/install.sh` installs or updates
OrcJo on a server over SSH. On a server with needrestart (Debian, Ubuntu) it also installs
`deploy/needrestart.conf`, so that a library upgrade does not restart OrcJo during a template
build.

Requirements:

- A Forgejo (≥ 15) token with `write:admin` for global runners (or the matching scope for
  org/repo/user runners).
- For each `[provider.NAME]` with `type = proxmox`: a Proxmox VE API token that can clone,
  configure, start, stop and destroy VMs in the resource pool named in that section (default
  `orcjo`), and use the guest agent.
- For each provider with `type = libvirt`: a host prepared with `deploy/provider-host.sh`,
  templates built with `templates/linux/build-libvirt.sh` or `templates/windows/build-libvirt.sh`,
  and `virsh` and `ssh` where OrcJo runs.
- For each provider with `type = podman`: a host prepared with `deploy/provider-host.sh`, an image
  built with `images/build.sh`, and `ssh` where OrcJo runs.
- For Proxmox, VM templates with the OrcJo mailbox bootstrap, made by
  `templates/linux/build-proxmox.sh` and `templates/windows/build-proxmox.sh`.

## Web interface

With a `[web]` section in the config, OrcJo serves pages that show its health, pools, waiting jobs
and machines, a history of jobs with statistics, and `/metrics` for Prometheus. You can change the
configuration there too, pause pools, remove machines, and build templates, which OrcJo can also
do on a schedule.
[docs/web.md](docs/web.md) explains how to set it up.

## Notifications

With a `[notify]` section in the config, OrcJo sends a message through a webhook (ntfy, Slack,
Mattermost, Matrix, Discord or plain JSON) when something needs attention, such as a provider that
does not answer. See [docs/notifications.md](docs/notifications.md).

## Job cache

Job machines live for one job, so what `actions/cache` saves would be lost with them. With a
`[cache]` section in the config it goes to a cache server: the same program, run with
`--cache-server` on a machine with disk space. [docs/cache.md](docs/cache.md) explains how to set it
up, and what keeps the repositories apart.

## How OrcJo tracks VMs

OrcJo needs no database to find its jobs and VMs (the web interface has one, for its accounts and
the history it shows). Each job VM carries a tag string, which a provider stores its own way (on
Proxmox, as the VM's PVE tags). Job VMs carry
`orcjo-job;p-<pool>;h-<job handle>;r-<runner id>;j-<job id>;rp-<repository id>;t-<template id>`,
and its runners have the description `orcjo:<job handle>`. Warm VMs carry
`orcjo-warm;p-<pool>;t-<template id>`. VMs that failed and are kept for a while (below) carry
`orcjo-kept;...;k-<unix time they go>`. OrcJo only destroys VMs with those tags and only deletes
ephemeral runners with that description.

Templates carry `orcjo-template;d-<definition>;b-<unix time>`: what they were built for, and when.
A pool with `templates = @<definition>` uses the newest one on each node (see
[docs/providers.md](docs/providers.md#which-template-a-pool-uses)).

## Which pool a job goes to

A pool can run a job if its `labels` include every label in the job's `runs-on` and, when the
pool has a `repos` list, the job's repository is on it. If several pools can, they are tried in
the order of their `priority` (highest first, 0 if it is not set) and then their names: first for a
warm VM, then for a free slot. So give pools on different
providers the same label to let jobs overflow from one to the next when it is full or down, and
give a pool a label of its own to let workflows ask for that provider. A pool where a launch
failed is tried last for five minutes. One whose machines keep failing to get to work makes no new ones
for a while (see [docs/web.md](docs/web.md#why-a-job-waits)).

Jobs get their VMs oldest first. With `repo_max = N` in a pool, one repository has at most N job VMs
there at once: its other jobs overflow to the next pool or wait, and later jobs of other
repositories pass them. A VM kept after a failure does not count for that.

With `max_memory` in a provider's section, all of OrcJo's machines on a node or host stay within that
much memory, whatever their pool
([docs/providers.md](docs/providers.md#how-much-memory-orcjo-may-use)).

## Warm VMs

A pool with `warm = N` keeps up to N VMs cloned, booted and waiting at the mailbox, with no
runner. A job takes one of them, if there is one, before a new clone is made: OrcJo registers
the runner, re-tags the VM as a job VM (adding `a-<unix time>`, from which `assign_timeout` and
`max_lifetime` count), and writes the mailbox. Warm VMs count against `max`. Waiting jobs come
first; warm VMs are cloned in the background only into the slots they leave free.

A warm VM is destroyed and replaced when it stops, when its guest agent has not answered within
`boot_timeout`, when it is older than `warm_max_age`, when its template is no longer one of the
pool's (it left `templates`, or a newer one was built for the definition the pool names), or when
the pool has more than `warm` (also after `warm` is lowered or `[orcjo] warm = off`). `--once`
never makes warm VMs.

`warm_hours = Mon-Fri 08:00-18:00, Sat 10:00-14:00` keeps them only then, by the server's clock:
outside these hours the pool's warm VMs are destroyed, and its jobs get a new clone. Without a day the
hours are for every day, and `Mon-Fri 22:00-06:00` ends the next morning.

## Looking at a VM that failed

The job's page in the web interface shows the end of what a VM that failed at its job wrote
([docs/web.md](docs/web.md#what-is-stored)). If that is not enough, set `keep_failed = 1800` in its
pool: OrcJo then keeps such a VM for that many seconds instead of destroying it. You can look at it on
its console, or run commands in it through its guest agent (`qm guest exec` on the Proxmox node,
`virsh qemu-agent-command` on a libvirt host). A VM counts as failed if its launch failed once it ran, if its runner never took
the job or went away, or if it switched itself off before its job began.

`--once` keeps none, and taking `keep_failed` out of a pool removes what it keeps.

OrcJo deletes the VM's runner first, so the VM takes no job any more, and the job gets another VM. A
pool keeps one VM at a time, and never past `max_lifetime`. The VM counts against `max`, which must be
2 or more. It goes by itself when its time is over; the Machines page can remove it earlier. Podman
pools can't keep containers.

An OrcJo from before `keep_failed` does not know these VMs: before you go back to one, remove them.

## Rebuilding a template in place

Before rebuilding a template in place, restart OrcJo with `warm = off`: PVE will not delete a
template that still has linked clones.
