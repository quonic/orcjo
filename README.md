# OrchJo

Forgejo runner orchestration for Proxmox

OrcJo polls Forgejo for waiting Actions jobs. For each job it registers a single-use
(ephemeral) runner, makes a linked clone of a VM template on Proxmox VE, and hands the clone
the runner token and job details through the QEMU guest agent. The VM runs that one job and
powers off, and OrcJo then destroys it. Linux and Windows Server 2025 templates are supported.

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
- A Proxmox VE API token that can clone, configure, start, stop and destroy VMs in the
  resource pool named in the config (default `orcjo`), and use the guest agent.
- VM templates with the OrcJo mailbox bootstrap, made by `spikes/ubuntu-template/build.sh` and
  `spikes/windows-template/build.sh`.

## How OrcJo tracks VMs

OrcJo keeps no database. Job VMs carry PVE tags `orcjo-job;p-<pool>;h-<job handle>;r-<runner id>`,
and its runners have the description `orcjo:<job handle>`. OrcJo only destroys VMs with those
tags and only deletes ephemeral runners with that description.
