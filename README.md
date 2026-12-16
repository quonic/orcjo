# OrcJo

Forgejo runner orchestration for Proxmox

OrcJo polls Forgejo for waiting Actions jobs. For each job it registers a single-use
(ephemeral) runner, makes a linked clone of a VM template on Proxmox VE, and hands the clone
the runner token and job details through the QEMU guest agent. The VM runs that one job and
powers off, and OrcJo then destroys it. Linux and Windows Server 2025 templates are supported.

Proxmox VE is the only provider so far; libvirt/QEMU and Podman are planned (#6).
[docs/providers.md](docs/providers.md) explains how providers work and how to add one.

See [docs/research.md](docs/research.md) for the design research and spike results.

## Build

Needs the [Odin](https://odin-lang.org/) compiler and libcurl.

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

Secrets come from environment variables or files named in the config, never from the config
itself. `deploy/orcjo.service` is a systemd unit.

Requirements:

- A Forgejo (≥ 15) token with `write:admin` for global runners (or the matching scope for
  org/repo/user runners).
- For each `[provider.NAME]` with `type = proxmox`: a Proxmox VE API token that can clone,
  configure, start, stop and destroy VMs in the resource pool named in that section (default
  `orcjo`), and use the guest agent.
- VM templates with the OrcJo mailbox bootstrap, made by `spikes/ubuntu-template/build.sh` and
  `spikes/windows-template/build.sh`.

## How OrcJo tracks VMs

OrcJo keeps no database. Each job VM carries a tag string, which a provider stores its own way
(on Proxmox, as the VM's PVE tags). Job VMs carry
`orcjo-job;p-<pool>;h-<job handle>;r-<runner id>;j-<job id>;rp-<repository id>`, and its runners
have the description `orcjo:<job handle>`. Warm VMs carry `orcjo-warm;p-<pool>;t-<template id>`.
OrcJo only destroys VMs with those tags and only deletes ephemeral runners with that description.

## Warm VMs

A pool with `warm = N` keeps up to N VMs cloned, booted and waiting at the mailbox, with no
runner. A job takes one of them, if there is one, before a new clone is made: OrcJo registers
the runner, re-tags the VM as a job VM (adding `a-<unix time>`, from which `assign_timeout` and
`max_lifetime` count), and writes the mailbox. Warm VMs count against `max`. Waiting jobs come
first; warm VMs are cloned in the background only into the slots they leave free.

A warm VM is destroyed and replaced when it stops, when its guest agent has not answered within
`boot_timeout`, when it is older than `warm_max_age`, when its template is no longer in the
pool's `templates`, or when the pool has more than `warm` (also after `warm` is lowered or
`[orcjo] warm = off`). `--once` never makes warm VMs.

Before rebuilding a template in place, restart OrcJo with `warm = off`: PVE will not delete a
template that still has linked clones.
