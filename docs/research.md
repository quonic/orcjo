# OrcJo research: ephemeral Forgejo runners on VMs and containers

Status: research notes, 2026-12-15. Forgejo is at v17.0.x (LTS v15.0.x); Forgejo Runner at v13.3.0.

This is a record of what was found and decided in December 2026, on one installation: its hosts, networks,
template numbers and repositories are that installation's, as they were on the day of each section.
It is not kept up to date. (Since then its templates have moved from VLAN 2 to VLAN 10, and Windows
templates get their programs from tool lists.) What OrcJo does now is in the [README](../README.md),
[providers.md](providers.md) and [web.md](web.md).

## TL;DR

- **Forgejo already has the building blocks** (since v15.0): an HTTP API to create *ephemeral*
  runners in any scope, an API to list *waiting jobs* filtered by labels, and
  `forgejo-runner one-job --handle <h>` to bind a runner to one specific job attempt.
  OrcJo does not need to fake anything. It is a reconcile loop over two APIs.
- **Not OAuth2, and webhooks only as an accelerator.** Use a personal access token of a
  dedicated (admin) service account and **poll** the jobs API. Forgejo 17 added workflow/job
  webhooks, but polling is the documented, reliable source of truth; a webhook can only
  "poke" the loop to poll sooner.
- **Proxmox is not the wrong choice**, especially for Windows: linked clones from a template
  plus the QEMU guest agent via the PVE API cover the whole lifecycle. But put it behind a
  provider interface so plain QEMU/KVM and Podman are peers, not afterthoughts.
- **Windows Server 2025 is feasible but is the riskiest part.** Forgejo publishes **no Windows
  runner binary**; it cross-compiles cleanly (verified: `GOOS=windows go build` of v13.3.0
  produced a PE32+ exe), and the `host` backend has Windows-aware code (Path var, pwsh →
  powershell fallback), but it is untested by us.
- **Odin is a good fit** for the recommended design: libcurl (vendor package, system
  libcurl 8.21 with unix-socket support) + `core:encoding/json` + `core:net`/`core:nbio` are
  all that is needed. No third-party Odin packages required.

## 1. The Forgejo side

### 1.1 APIs we need (verified against Forgejo's swagger, 18.0-dev)

Identical endpoint sets exist in four scopes. `{scope}` is one of
`admin` (global), `orgs/{org}`, `repos/{owner}/{repo}`, `user`:

| Purpose | Method + path |
|---|---|
| List waiting/running jobs | `GET /api/v1/{scope}/actions/runners/jobs?labels=a,b,c`, or without `labels` for all of them (Forgejo 15 to 17) |
| Create runner | `POST /api/v1/{scope}/actions/runners` body `{"name","description","ephemeral":true}` → `{"id","uuid","token"}` |
| Get runner | `GET /api/v1/{scope}/actions/runners/{runner_id}` |
| Delete runner | `DELETE /api/v1/{scope}/actions/runners/{runner_id}` |
| List runners | `GET /api/v1/{scope}/actions/runners?visible=&page=&limit=` |

Job objects (`ActionRunJob`): `id, attempt, handle, run_id, repo_id, owner_id, name, needs,
runs_on[], status, task_id, html_url, steps`.

Important semantics (from Forgejo docs and the [autoscaling write-up][aahlenst]):

- **Scope inheritance:** the admin (global) jobs list includes jobs from org/user/repo scopes.
  A global ephemeral runner can take any job.
- **Label filter is a superset match:** the `labels` query must contain *every* label in a
  job's `runs-on`, otherwise the job is filtered out. Without `labels` the list has every job, so
  OrcJo leaves it out and matches each job to a pool itself (`job.runs_on ⊆ pool.labels`).
- **A job stays in the list while it runs**, with `status: running` (seen on 17.0.2), so being
  listed does not mean that no runner has taken it.
- **Only "active" jobs are listed** (not jobs blocked by a concurrency group), but
  `status: waiting` does not guarantee the job is ready ([forgejo#10259]). Hence the runner
  must use `--wait`.
- **`handle` identifies one attempt** of a job; `id` is stable across re-runs. Use `handle`.
- **`--handle` only works reliably if every runner for those labels uses it**; a normal
  runner can take the job first. OrcJo should own all runners for its labels.
- **Ephemeral runners** get at most one job and are auto-removed after it. A runner that
  never gets a job lingers. Forgejo has no timeout for this, so OrcJo must `DELETE` it
  on its own timeout.
- **Runner labels are not set at registration** via the API. The runner announces them
  (`one-job --label name:scheme`).

### 1.2 How the runner inside a VM gets started

```
forgejo-runner one-job \
  --url https://forgejo.example \
  --uuid <uuid from POST> \
  --token-url file:/run/orcjo/token \
  --label windows-2025:host \
  --handle <job.handle> \
  --wait
```

`--token-url` **only accepts `file:` URLs** (checked in source: `ResolveSecretURL`), so
OrcJo has to put the token *into* the guest. Options:

1. **QEMU guest agent** (`guest-file-write` + `guest-exec`): works for Linux and Windows,
   needs no network path from guest to OrcJo, and allows warm pools (see §3.3). **Recommended.**
2. cloud-init / cloudbase-init user-data: works, but bakes the credential into a config drive
   at clone time and rules out warm pools.
3. SSH/WinRM: needs guest networking + host keys; more moving parts.

### 1.3 Authentication: OAuth2 vs webhook vs token

| Option | Verdict |
|---|---|
| OAuth2 application | **No.** OAuth2 in Forgejo is for users signing in / delegating to an app. A daemon ends up holding a user token anyway, with an extra consent flow and refresh handling. |
| Webhook | **Optional accelerator only.** Forgejo 17 added workflow/job status webhooks ([release coverage][fj17]), but semantics are still settling (e.g. [forgejo#13801]: run webhook fires for cancelled runs as failures). Webhooks also have to be configured per repo/org (or system-wide by an admin), and a lost delivery means a stuck job. Use it only to trigger an immediate poll. |
| Personal access token (PAT) of a service account | **Yes.** Forgejo has no runner-only or org-level tokens, so the token has full power within its scope. Store it like a root credential. |

Token scopes per runner scope (to be confirmed on your instance):
global → `write:admin` (account must be site admin); org → `write:organization`;
repo → `write:repository`; user → `write:user`.

**Global vs org vs repo runners:** because the global jobs list already includes every
scope, *global runners cover everything*. Org/repo pools are still useful as trust
boundaries (e.g. a pool on a different Proxmox node/network for one org, or a repo-only
Windows pool). Model it as a `scope` field on each pool; the code path is identical except
for the URL prefix.

**Minimum versions:** Forgejo ≥ 15.0 (ephemeral API, `--handle`), Forgejo Runner ≥ 12.8
(API-created runners); runner ≥ 13.x for the plugin protocol (§2, option B). Webhook poke
needs Forgejo ≥ 17.

## 2. Two architectures

### Option A: external orchestrator; runner runs inside the guest (recommended)

```
             poll jobs / create+delete runners (PAT)
  Forgejo  <------------------------------------------  OrcJo (Odin daemon)
     ^                                                     |
     | runner protocol (job, logs)                         | provider API
     |                                                     v
  [ VM/CT: forgejo-runner one-job --handle h ]  <---  Proxmox | QEMU | Podman
         (token pushed in via guest agent)
```

- Uses only stable, documented REST APIs on both sides. Plain JSON over HTTP, a good fit
  for Odin + libcurl.
- The guest runs the runner with the `host` backend. Inside a throwaway VM, that gives
  full isolation for the job, but the job can read the runner token. Ephemeral mode limits
  what a stolen token can do to that one job.
- Linux guests may instead use the `docker://` backend inside the VM if you want
  container-image jobs.
- Cost: a runner binary + toolchain in every template; boot latency per job (mitigated by
  warm pools).

### Option B: runner backend plugin (watch, don't build first)

Forgejo Runner v13 (present in your installed v13.2.1) has an **alpha gRPC "BackendPlugin"
protocol** (`act/plugin/proto/v1alpha/plugin.proto`, MIT-licensed): `Capabilities, Create,
Start, Exec (streaming), CopyIn/CopyOut (tar), Remove`. A label like
`win:orcjo://win2025` routes a job to a plugin at `unix:///path` or `host:port`, configured
under `plugins:` in the runner config. `CreateResponse` explicitly supports Windows
(`path_separator`, `environment_case_insensitive`, `os`, `arch`).

- Pro: no runner binary or Forgejo credential ever enters the guest. The runner stays on a
  trusted Linux host, and the plugin just provisions VMs and executes commands.
- Con: the protocol is **alpha and may change incompatibly**. It needs gRPC (HTTP/2 +
  protobuf), which is heavy in Odin (you would bind nghttp2 and hand-roll protobuf). Go is the
  natural language for it. Streaming `Exec` into a Windows VM needs SSH/WinRM; the
  guest agent's `guest-exec` is poll-based, not streaming.
- Verdict: design OrcJo's provider layer so a plugin front-end could be added later,
  but ship Option A first.

## 3. Execution providers

A small internal interface keeps backends interchangeable:

```
provision(pool) -> instance   // clone/boot or create container
ready(instance) -> bool       // guest agent ping / container running
deliver(instance, files, cmd) // write token file, start one-job
state(instance) -> running | exited | gone
destroy(instance)
list_owned() -> []instance     // for crash recovery (tagged resources)
```

### 3.1 Proxmox VE (REST, `Authorization: PVEAPIToken=user@realm!tokenid=secret`)

| Step | Endpoint |
|---|---|
| Next VMID | `GET /api2/json/cluster/nextid` |
| Linked clone of template | `POST /nodes/{node}/qemu/{tpl}/clone` `newid, name, full=0, pool, description` |
| Wait for task | `GET /nodes/{node}/tasks/{upid}/status` |
| Tag for ownership/recovery | `PUT /nodes/{node}/qemu/{vmid}/config` `tags=orcjo;pool-x` |
| Start | `POST /nodes/{node}/qemu/{vmid}/status/start` |
| Guest agent ready | `POST /nodes/{node}/qemu/{vmid}/agent/ping` |
| Push token | `POST /nodes/{node}/qemu/{vmid}/agent/file-write` `file, content` |
| Run runner | `POST /nodes/{node}/qemu/{vmid}/agent/exec` `command[]` → pid; `GET .../agent/exec-status?pid=` |
| Destroy | `POST .../status/stop` then `DELETE /nodes/{node}/qemu/{vmid}?purge=1&destroy-unreferenced-disks=1` |
| Linux containers | `/nodes/{node}/lxc/...` (clone/start/delete); PVE 9.1 can create LXC from OCI images (tech preview) |

Notes: linked clones need thin storage (LVM-thin, ZFS, Ceph, qcow2 on dir). There are reports
that templates created *via API* in one call didn't support linked clones; convert the
template separately ([PVE forum][pve-linked]). The API token needs `VM.Clone,
VM.Allocate, VM.Config.*, VM.PowerMgmt, VM.Audit, Datastore.AllocateSpace` plus the PVE 9
guest-agent privileges `VM.GuestAgent.Audit` (ping), `VM.GuestAgent.FileWrite` (token
delivery) and `VM.GuestAgent.Unrestricted` (`agent/exec`) on the target pool/storage. Make a dedicated pool and grant only on it.

The CCCHH project [forgejo-runner-pve-ubuntu-latest][ccchh] is a useful reference for building
a GitHub-runner-image-compatible Ubuntu template for PVE (Packer + `qm guest exec` to
register). Theirs are long-lived runners, not ephemeral.

### 3.2 Direct QEMU/KVM (no libvirt)

- Instant linked clone: `qemu-img create -f qcow2 -b tpl.qcow2 -F qcow2 job.qcow2`.
- Control over unix sockets with JSON: **QMP** (`-qmp unix:...`) for power/status and **QGA**
  (`-chardev socket,...` + `virtserialport org.qemu.guest_agent.0`) for file-write/exec. Same
  guest-agent protocol as Proxmox uses, so the guest-side setup is shared.
- Big latency win available: **boot the template once, save RAM state, and start each job
  from it** (`-incoming "exec:cat state"` or `loadvm` on an internal snapshot) for
  second-scale "boots", even for Windows. Caveats: clock and DHCP lease resync after
  restore. Use a host-only/NAT network per VM, and run `w32tm /resync` (or chrony) after
  resume.
- libvirt is optional. `virsh`/libvirt add XML and a daemon but no capability we need.
  Skip it initially.

### 3.3 Podman (libpod REST over `unix:///run/user/$UID/podman/podman.sock`)

- libcurl `CURLOPT_UNIX_SOCKET_PATH` (present in Odin's vendor curl) talks to it directly.
- Run `forgejo-runner one-job` in a fresh container per job, with the token passed as a
  podman secret / bind-mounted file. Good for trusted Linux workloads. Weaker isolation
  than a VM; for untrusted code, prefer VMs (or rootless podman + no nested container access).
- Note the runner's own `docker://` backend can also point at the podman socket. That is the
  simplest possible "Linux pool": an orchestrated `one-job` process on the host, one
  container per job.

### 3.4 Warm pools

For each pool, keep `N` instances booted **without credentials**. When a job appears, the only
critical-path work is `POST runner` + `file-write` + `exec`, i.e. about a second. Because the
token goes in via the guest agent *after* boot, this works for Windows and Linux alike.
Replenish in the background. This matters most for Windows (cold boot of a linked clone is
roughly 30–90 s, plus 1–3 min if the template is sysprepped).

## 4. Windows Server 2025 guests

- **Runner binary:** build it yourself (`GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build`;
  verified to compile for v13.3.0, ~34 MB). No official releases; a community build exists
  (`Crown0815/forgejo-runner-windows`, unverified). Running on the `host` backend under Windows is the
  #1 thing to spike.
- **Template contents:** virtio-win drivers + **qemu-guest-agent** (from virtio-win ISO),
  Git for Windows, Node.js LTS (required for JS actions like `actions/checkout`), PowerShell 7
  (`pwsh`; the runner falls back to `powershell`), your toolchains (VS Build Tools, etc.).
  Disable automatic Windows Update reboots and Defender-scan the workdir less aggressively.
- **PVE settings:** OS type `win11` (used for 2025), q35, OVMF/UEFI, VirtIO SCSI, VirtIO net.
- **Sysprep:** for throwaway, non-domain-joined VMs, skipping sysprep is common and saves
  minutes per boot. Duplicate SIDs don't matter if the VM never joins a domain. If you need
  unique hostnames, set them through the guest agent.
- **Licensing:** evaluation media expires (180 days). Plan template rebuilds (Packer) or
  use properly licensed media. Datacenter edition licensing of the host's cores covers
  unlimited VMs on that host. Check your licensing situation; it is outside this project's scope.
- **Build the template with Packer** (`proxmox-iso` builder or QEMU builder) so it is
  reproducible. Community Packer templates for WS2019/2022/2025 on PVE exist
  ([PVE forum][pve-packer]).

## 5. Prior art

| Project | What | Relevance |
|---|---|---|
| [KEDA Forgejo scaler][keda] | K8s ScaledJob per pending job, runs `one-job` | Same polling idea, K8s-only |
| [neodymium6/forgejo-ephemeral-runner][neo] | K8s controller: poll jobs API → create ephemeral runner → Pod with `one-job --handle` → cleanup | **Closest to OrcJo's design**; read its timeouts/cleanup logic |
| [ultimaterex/forgejo-runner-k8s][ultimaterex] | KEDA-based | K8s-only |
| [GARM][garm] | Mature runner manager for GitHub + **Gitea** with pluggable providers (LXD, Incus, OpenStack, K8s, clouds) | No Proxmox provider, Forgejo untested, Go. A Forgejo-ephemeral-API-native tool is simpler |
| Runner PR [#1382][fc] | Firecracker backend prototype | Plugin-style direction (Option B) |

Nobody appears to have built a Proxmox/QEMU + Windows ephemeral orchestrator for Forgejo yet.

## 6. Proposed OrcJo design (Option A)

**Reconcile loop** (every ~5 s, or immediately on webhook poke):

1. For each configured scope: `GET {scope}/actions/runners/jobs` (first with `labels=<union of pool labels>`; without it since #41).
2. For each `waiting` job whose `handle` is not yet assigned, pick the first pool with
   `runs_on ⊆ pool.labels` and free capacity.
3. `POST {scope}/actions/runners {"name":"orcjo-<pool>-<short>","ephemeral":true}` → id/uuid/token.
4. Take a warm instance (or provision one), push the token file, exec `one-job --handle ...
   --wait`, and append `; shutdown` so the guest powers off when the job ends.
5. Watch: when the instance is stopped/exited, destroy it, then `DELETE` the runner (harmless if
   Forgejo already removed it).
6. Timeouts: boot (e.g. 5 min), assignment (job vanished or taken by someone else, e.g. 10
   min), max job duration (per pool). On timeout: destroy instance + delete runner.

**Stateless crash recovery:** encode ownership in the resources themselves. Use the Proxmox tag
`orcjo`, a VM description/QEMU pidfile metadata with `{pool, handle, runner_id}`, and runner
names prefixed `orcjo-`. On startup, list both sides and reconcile, so no database is needed.

**Config sketch** (INI/JSON; Odin has `core:encoding/ini` and `json`):

```ini
[forgejo]
url = https://forgejo.example
token_file = /etc/orcjo/forgejo.token
poll_interval = 5s

[provider.pve1]
type = proxmox
url = https://pve1:8006
node = pve1
token_id_env = PROXMOX_TOKEN_ID
token_secret_env = PROXMOX_TOKEN_SECRET
pool = orcjo

[pool.win2025]
provider = pve1
scope = global                ; or org:myorg / repo:owner/name
template = 9000
labels = windows-2025:host,windows-latest:host
max = 2
warm = 1
runner_path = C:\orcjo\forgejo-runner.exe
token_path = C:\orcjo\token

[pool.linux-podman]
provider = podman-local
scope = global
image = code.forgejo.org/forgejo/runner:13
labels = docker:docker://node:lts,ubuntu-latest:docker://node:lts
max = 8
```

**Odin dependency budget:** `vendor:curl` (HTTP client for Forgejo, PVE, and Podman over unix
socket), `core:encoding/json`, `core:encoding/ini`, `core:net` + `core:sys/posix` (QMP/QGA unix
sockets; tiny HTTP/1.1 listener for webhook + `/metrics`), `core:thread`/`core:nbio`. That is
zero third-party packages. Note that Proxmox's TLS cert is usually self-signed, so support
`CURLOPT_CAINFO` with a pinned CA rather than disabling verification.

## 7. Spikes, in order of risk

1. **Windows host-mode runner:** in a WS2025 VM, run the self-built `forgejo-runner.exe one-job`
   against your Forgejo with a manually API-created ephemeral runner; run a workflow using
   `actions/checkout`, `pwsh`, and a cache/artifact step.
2. **Proxmox happy path by hand** (curl): linked clone → start → `agent/ping` → `file-write` →
   `exec` → shutdown → delete. Measure clone+boot time for Linux and Windows templates.
3. **Forgejo API by hand:** create global ephemeral runner, list jobs with labels, confirm
   `--handle` binding and auto-removal, confirm the PAT scopes needed on your instance.
4. **Warm pool:** confirm a booted-but-idle VM can receive a token late and pick up its
   assigned job; measure end-to-end queue latency.
5. (Later) direct-QEMU provider with RAM-state restore; Podman provider.

## 8. Target environment and what it implies

| Fact | Value |
|---|---|
| Forgejo | 17 |
| Proxmox | 3-node cluster `pve1`, `pve2`, `pve3`; API at `https://pve1.spyingwind.com:8006/` |
| Storage | ZFS (local per node) |
| OrcJo host | a VM on the Proxmox cluster |
| Trust | PRs only from the owner and trusted friends, for now |

**Forgejo 17:** every API in §1 is available, and so are the job webhooks. Plan: poll every
~5–10 s, and register an optional system/org webhook that only triggers an immediate poll.

**ZFS is local storage, so linked clones stay on one node.** A PVE linked clone on ZFS is a
`zfs clone` of the template's snapshot. That is instant and thin, but only on the **same node
and same storage** as the template. Consequences:

- Keep **one template per node** for each image (e.g. `win2025` = VMID 9000 on pve1, 9001 on
  pve2, 9002 on pve3). Build the image once (Packer), then restore/copy it to each node and
  convert it to a template there. Pool config maps `node → template VMID`.
- OrcJo's scheduler picks a node by free RAM/CPU (`GET /cluster/resources?type=node`)
  and clones from that node's template. Never clone across nodes. That would be a full copy.
- Any node's API proxies requests for every other node (`/nodes/pve2/...` via pve1). Still
  configure all three API URLs so OrcJo survives pve1 being down.

**OrcJo as a VM in the same cluster:**

- Guest-agent delivery needs no network path from OrcJo to job VMs. Only OrcJo → PVE API
  (8006) and OrcJo → Forgejo are required.
- Job VMs need outbound access to Forgejo (the runner talks to Forgejo directly) and
  usually to the internet. Put them on a dedicated **PVE SDN zone/VNet or VLAN** that can't
  reach the LAN or the OrcJo VM. This matters once untrusted PRs are possible.
- OrcJo must only touch resources it owns: the PVE pool `orcjo` **and** the tag `orcjo`. Its
  own VM stays outside that pool.
- The direct-QEMU provider is not needed in production (it would mean nested virtualization).
  Keep it as a dev/test backend for this workstation, or drop it.

**Trust model, now and later:**

- Now (trusted contributors): unprivileged **LXC pools** on ZFS (instant clones, ~1–2 s start)
  or Podman are fine for Linux jobs. VMs are needed only for Windows and for jobs that need
  Docker/KVM inside.
- If OrcJo is published or used for untrusted PRs: each pool gets a `trust` level, and
  untrusted labels map only to VM pools on the isolated network. Require maintainer approval
  before workflows from forks run.

**Proxmox credentials:** the token in `.env` belongs to `root@pam`. Before OrcJo runs
unattended, create a dedicated user (e.g. `orcjo@pve`) with a privilege-separated API token.
Grant a custom role only on `/pool/orcjo`, the ZFS storage, the template VMIDs and the SDN
zone. Root tokens are fine for the manual spikes below.

**Connectivity / TLS:** the nodes serve **Let's Encrypt** certificates for
`pveN.spyingwind.com` (no IP SANs). OrcJo must connect by hostname with normal CA
verification. With an IP URL, verification fails, so map name → IP (curl `--resolve` /
`CURLOPT_RESOLVE`) when DNS isn't available. The dev workstation couldn't resolve the `pveN`
names at first, although `git.spyingwind.com` resolves publicly. Since 2026-12-16 the names
resolve on the workstation and on the service VM (§16).

### 8.1 Observed state (read-only probe, 2026-12-15)

- **PVE 9.3.1**, cluster `home1`, quorate. pve1 192.168.1.17, pve2 192.168.1.20,
  pve3 192.168.1.245. Each node has 16 vCPU and 64 GB RAM; pve1 has ~29 GB in use,
  pve2/pve3 ~10–12 GB.
- Storage: `local-zfs` (zfspool `rpool/data`, images+rootdir) and `local` (dir: iso,
  vztmpl, snippets, backup) on every node. No shared storage. SDN: none configured.
- Network: one VLAN-aware `vmbr0` per node. The existing template uses VLAN tag 2.
- Existing pools: Development, GameServers, Monitoring, Test. **No `orcjo` pool yet.**
- Templates: **999 `ubuntu-noble-cloudinit` on pve1** (agent enabled, cloud-init, 3.5 GB disk,
  VLAN 2). 111 `win11-image` (pve1) and 109 `server22-image` (pve3) also exist.
- ISOs: Windows Server **2022**, 2016, 2012 R2 and 2008, Win10/11, and `virtio-win.iso`.
  **No Windows Server 2025 ISO** on any node yet.
- The Forgejo server itself is VM 103 on pve1, and the PVE token can see and act on it.
  That is one more reason for OrcJo to be fenced to its own pool + tag + a
  least-privilege user.
- **Forgejo 17.0.2.** The token's user is a site admin. One existing *non-ephemeral*
  global runner: `win-runner` (v13.2.1, label `windows-vm`). OrcJo pools must use
  **different labels** (e.g. `orcjo-win2025`, `orcjo-ubuntu-24.04`), because `--handle`
  binding only works when no other runner can grab the same jobs (§1.1). The jobs
  list was empty at probe time.

## 9. Revised first spikes

1. Forgejo (from anywhere): create a global ephemeral runner via API, list jobs, run
   `one-job --handle` on a Linux box, confirm auto-removal. Confirm the PAT scopes.
2. PVE by hand with curl: Ubuntu template on pve1 → linked clone → start → `agent/ping` →
   `agent/file-write` → `agent/exec one-job` → shutdown → delete. Time each step.
3. Same flow with an unprivileged LXC template (`/nodes/{node}/lxc/{id}/clone`), with the
   token pushed via `pct push`-equivalent (the API has no file-write for LXC, so that path
   needs an exec mechanism: SSH to the node, or bake a small fetch-once token server
   into OrcJo on the isolated network).
4. Windows Server 2025 template + self-built `forgejo-runner.exe`: run a real workflow.
5. Template-per-node replication and the node scheduler.

## 10. Spike 1+2 results: Linux ephemeral runner on PVE (2026-12-15) ✅

Scripts: [`spikes/lib.sh`](../spikes/lib.sh), [`spikes/ubuntu-template/`](../spikes/ubuntu-template/)
(template build), [`spikes/run-job.sh`](../spikes/run-job.sh) (one job, end to end).
Test repo: `quonic/orcjo-test` (private), workflow `runs-on: orcjo-ubuntu-24.04`.

**Timeline of one job** (template 9100 on pve3, linked clone, 2 vCPU / 4 GB):

| t | step |
|---|---|
| 0 s | `GET /admin/actions/runners/jobs?labels=orcjo-ubuntu-24.04` → job with `handle` |
| 0 s | `POST /admin/actions/runners {"ephemeral":true}` → id/uuid/token |
| 2 s | ZFS linked clone done |
| 4 s | VM started |
| 16 s | guest agent answers (≈12 s boot) |
| 19 s | token written (`agent/file-write`), `one-job --handle … --wait` started (`agent/exec` + `systemd-run`) |
| 25 s | job finished, guest powered itself off |
| 30 s | VM destroyed. **Forgejo had already removed the ephemeral runner.** |

Job log confirms it ran in the clone (`Runner … v13.3.0 received task`, `Ubuntu 24.04.5`,
`🏁 Job succeeded`). **Queue-to-running ≈ 19 s with a cold clone**; a warm pool would cut
that to about 3 s.

**Findings:**

1. **Stock Ubuntu cloud images lack `qemu-guest-agent`.** OrcJo needs its own template.
   It is built from template 999 with a cloud-init *vendor snippet* (agent, git, jq, the
   checksum-verified `forgejo-runner` 13.3.0, `runner` user). Then `cloud-init clean
   --machine-id`, then convert to template. The build takes ≈ 2 min.
2. **The PVE API cannot upload snippets** (`content=snippets` is not an upload type). Template
   builds need a shell on the node (scp to `/var/lib/vz/snippets/`), or a guest-agent-less
   alternative. That is acceptable for an admin-time build step; the job loop itself is pure API.
3. **pve1 and pve2 cannot currently give new VMs a working VLAN 2 network.** They run the
   VLAN-aware `vmbr0` *and* a legacy `vmbr0v2` bridge on `enp2s0.2` (still used by running
   VMs 103 Forgejo, 126, and 120). The `enp2s0.2` sub-interface swallows inbound VLAN 2
   frames, so a newly started VM sends DHCP discovers, the offers from `192.168.2.1` arrive
   on `enp2s0`, and the VM's tap transmits nothing. pve3 has no legacy bridge and works.
   Fix (the user's call, with a maintenance window): restart/migrate the VMs on `vmbr0v2` so
   they re-attach to the VLAN-aware bridge, then remove `enp2s0.2`/`vmbr0v2`. Until then,
   OrcJo pools must use **pve3 only**.
4. **VLAN 2 = `192.168.2.0/24`, DHCP/gateway `192.168.2.1`.** The PVE cloud-init network config
   copies the host's resolver (`192.168.1.1`, `search spyingwind.com`) into guests. It
   worked here, but setting `nameserver`/`searchdomain` on the template explicitly is better.
5. **Forgejo token scopes:** `read:admin` was enough to *list* jobs and runners; **creating/
   deleting runners needs `write:admin`**. Creating the test repo needed `write:user`
   (spike-only). OrcJo in production: `write:admin` (+ `read:admin`).
6. **`--handle` binding and ephemeral auto-removal work as documented** on Forgejo 17.0.2 +
   runner 13.3.0. OrcJo's `DELETE` after the job is just a safety net. Forgejo returns 404
   because the runner is already gone.
7. **VM name becomes the guest hostname.** Labels with dots (`ubuntu-24.04`) truncated it.
   Sanitize names (`[a-z0-9-]`).
8. Bug found in our own helper: `curl … | python` without `pipefail` hid an HTTP 500 and made
   a failed agent ping look like success. The Odin implementation must check HTTP status
   *and* the PVE `data`/`message` fields explicitly.

## 11. Windows plan (from the existing `runepad` VM)

The current Windows runner (`win-runner`, label `windows-vm`) is a persistent libvirt VM on the
dev workstation, built by `~/Projects/runepad/tools/vm/windows/` (`vm.sh`, `autounattend.xml.in`,
`setup.ps1`, `provision.ps1`, `build-runner.sh`). It already shows that **`forgejo-runner`
v13.2.1 cross-compiled for Windows works in host mode** on Windows Server 2025, so §7 spike 1 is
largely de-risked. It may be decommissioned once OrcJo replaces it.

Key constraint it reveals: **runepad's Windows jobs need an interactive desktop session**
(tests open windows). That rules out starting the runner via `agent/exec`, because qemu-ga runs
as SYSTEM in session 0. Design instead:

- The template auto-logs on as Administrator (as runepad's `setup.ps1` does). A **logon
  scheduled task** (interactive, highest privileges) runs an OrcJo bootstrap script that
  **waits for a mailbox**: `C:\orcjo\job.json` (`url`, `uuid`, `label`, `handle`) +
  `C:\orcjo\token`.
- OrcJo delivers both with `agent/file-write` (works from session 0; only *starting* the
  runner has to happen in the user session), then the task runs
  `forgejo-runner.exe one-job --token-url file:///C:/orcjo/token --handle … --wait`, deletes
  the token, and runs `shutdown /s /t 0`.
- The same mailbox pattern also works for Linux (a systemd path unit) and for warm pools: the
  VM idles at the mailbox until a job is assigned.

Template build on PVE, adapted from `vm.sh create`:

1. Upload `~/iso/Windows-Server-2025-Eval.iso` (8.2 GB) and the pinned `virtio-win-0.1.302.iso`
   to `pve3:local` (API upload, `content=iso`). Build the unattend ISO (autounattend +
   `setup.ps1` + SSH key + password) locally with `xorriso`, upload it, and delete it after
   the install (it holds the password).
2. Create the VM via API: `ostype=win11`, q35, OVMF (`efidisk0`, pre-enrolled keys off as in
   runepad), `tpmstate0` v2.0, `cpu=host`, virtio-scsi + virtio-net on VLAN 2, `agent=1`,
   8 vCPU / 16 GB, 120 GB on `local-zfs`.
3. Unattended install. Additions to runepad's scripts: install **qemu-guest-agent** from the
   virtio-win ISO (`guest-agent\qemu-ga-x86_64.msi`) and the virtio guest tools, and register
   the **OrcJo mailbox task** instead of the persistent `daemon` task.
4. Provision over SSH as today (Git, Node.js, VS Build Tools, Odin, ols, runner exe).
   Toolchain contents stay runepad-specific, which suggests per-repo/per-pool Windows templates.
5. Shut down → convert to template. Rebuild before the 180-day evaluation expiry (clones
   inherit the template's install date).

Capacity: at 8 vCPU / 16 GB per Windows job, each 16-core / 64 GB node fits about 2 Windows
jobs alongside its normal load. Start with `max = 1–2` on pve3.

Cut-over: OrcJo's Windows pool advertises **`windows-vm`** (the label runepad's `windows.yml`,
`release.yml` and `nightly.yml` already use) only *after* `win-runner` is deleted from Forgejo
(`DELETE /admin/actions/runners/5`) and the libvirt VM is shut down. Two runners on one label
would break `--handle` binding (§1.1).

## 12. Spike 3 results: Windows Server 2025 ephemeral runner on PVE (2026-12-15) ✅

Prerequisite fixed by the owner: pve1/pve2 rebooted, so the legacy `vmbr0v2`/`enp2s0.2` are gone
and all three nodes now have only the VLAN-aware `vmbr0` (finding 3 in §10 is resolved).

Scripts: `spikes/windows-template/` (now [`templates/windows/`](../templates/windows/)) (`build.sh create|provision|finalize`,
`autounattend.xml.in`, `setup.ps1`, `bootstrap.ps1`, `install-orcjo.ps1`),
[`spikes/run-job-windows.sh`](../spikes/run-job-windows.sh), [`spikes/screenshot.sh`](../spikes/screenshot.sh)
(QEMU `screendump` via the node, for watching unattended installs).

**Template 9200 `orcjo-win2025` on pve3** (8 vCPU, 16 GB, 120 GB ZFS, OVMF, TPM 2.0, q35,
virtio-scsi-single, VLAN 2, agent on):

| stage | time | notes |
|---|---|---|
| ISO upload to pve3 (rsync) | ~75 s | 8.2 GB at ~115 MB/s; SHA-256 checked on both ends |
| `create`: unattended install + first-logon setup | ~8 min | guest agent up at 470 s, SSH at 489 s |
| `provision`: runepad toolchain + runner + mailbox task | ~20 min | VS Build Tools dominate; Odin + ols built |
| `finalize` → template | 6 s | |

Changes vs runepad's libvirt build: `vioscsi` driver paths (PVE uses virtio-scsi, runepad used
virtio-blk), `virtio-win-gt-x64.msi` + `qemu-ga-x86_64.msi` at first logon, OrcJo's own key/password
(`~/.local/share/orcjo-win`), and the **`orcjo-bootstrap` logon task** in place of runepad's
persistent `daemon` task.

**One job, end to end** (`runs-on: orcjo-win2025`, `actions/checkout@v4` + PowerShell):

| t | step |
|---|---|
| 0 s | job found; ephemeral runner created |
| 3 s | linked clone of 9200 |
| 16 s | guest agent up (Windows boots + auto-logon in ≈12 s from a linked clone) |
| 16 s | mailbox delivered: `C:\orcjo\token`, then `C:\orcjo\job.json` (two `agent/file-write`s) |
| 52 s | job done, VM powered itself off |
| 56 s | VM destroyed; Forgejo had already removed the runner |

The job log confirms: `session id: 1  interactive: True` (the **interactive desktop session**, as
runepad's GUI tests need), `Microsoft Windows Server 2025 Standard Evaluation`, 8 CPUs, git
2.56, Node 26.13 (JS actions work), Odin `dev-2026-12`, checkout of the repo. `🏁 Job succeeded`.

**Design conclusions:**

- **The mailbox is the delivery mechanism for both OSes.** OrcJo only ever does `agent/file-write`
  (token, then `job.json`). No `agent/exec`, no SSH, no `VM.GuestAgent.Unrestricted` privilege.
  Linux templates should get the same bootstrap (a systemd unit waiting on `/run/orcjo/job.json`),
  which also makes warm pools trivial: a booted VM simply waits at the mailbox.
- A Windows linked clone is usable in ~16 s, so no RAM-snapshot tricks are needed.
- Eval licence: the template was installed 2026-12-15, so rebuild it (`build.sh create`, ~30 min
  in total) before **2027-06-13**.
- Cut-over of `win-runner` waits for the OrcJo daemon. Today a job only runs when someone starts
  `run-job-windows.sh`. Deleting `win-runner` now would leave runepad's `windows-vm` jobs queued.

[aahlenst]: https://aahlenst.dev/blog/autoscaling-forgejo-runner/
[forgejo#10259]: https://codeberg.org/forgejo/forgejo/issues/10259
[forgejo#13801]: https://codeberg.org/forgejo/forgejo/issues/13801
## 13. The OrcJo service, first version (2026-12-15) ✅

`src/` is the daemon, in Odin with only `vendor:curl` (libcurl) beyond the core library:
`http.odin` (libcurl wrapper), `proxmox.odin` and `forgejo.odin` (API clients), `config.odin`
(INI config, secrets from env vars or files), `model.odin` (tags, pool matching, placement,
mailbox) and `orcjo.odin` (main loop). `odin test src` covers the pure parts. Release build:
about 830 KB.

Each poll (default 5 s):

1. List cluster VMs. VMs tagged `orcjo-job` are job VMs (state lives only in tags).
2. List waiting jobs once per scope, also those that no pool can run (for the Overview page).
3. Reap job VMs that are stopped (job done), too old (`max_lifetime`), or past `assign_timeout`
   while their job is still waiting or their runner is offline or has been gone for 60 s
   (`GONE_GRACE`: a runner goes when its job ends, and the VM then needs time to power off). A VM
   whose job has left the waiting list while its runner stays idle for 60 s is reaped at any age
   (see §15). Both times are kept in memory, so `--once` never sees them pass.
4. For each waiting job not already served: pick the first pool (by name) whose labels cover
   all of its runs-on, check `max`, pick the template on the online node with the most free
   memory, and start a launch thread: ephemeral runner (description `orcjo:<handle>`) → linked
   clone (nextid + clone serialized) → tags → start → wait for the guest agent → write token,
   then job.json. A failed launch undoes its runner and VM, and the job is not retried for 60 s.
5. Every 12th poll, delete OrcJo runners that no VM or launch refers to.

The Ubuntu template (9101) now uses the same mailbox design as Windows:
`orcjo-bootstrap.service` (with `RuntimeDirectory=/run/orcjo`, mode 0700) waits for the
files, runs `forgejo-runner one-job --handle … --wait` as user `runner`, and powers off
whatever happens. OrcJo makes no `agent/exec` calls.

Test results (template 9101 and 9200 on pve3, both workflows dispatched together):

| Job | Runner and VM made → job delivered | Delivered → VM destroyed | Result |
|---|---|---|---|
| Linux (run 4) | 17 s | 23 s | success |
| Windows Server 2025 (run 5) | 18 s | 42 s | success |

With Linux template 9100 (no bootstrap), delivery failed as expected. OrcJo destroyed the VM,
deleted the runner and left the job waiting.

Known gaps:

- ~~If a job is cancelled before a runner takes it, its VM idles until `max_lifetime`.~~ Fixed,
  see §15.
- The Windows bootstrap passes only the first runs-on label to the runner, so jobs with more
  than one label are not supported on Windows. Fixing this needs a template rebuild.
- Not done yet: warm pools, a least-privilege `orcjo@pve` user, metrics, and other backends
  (plain QEMU, Podman).

## 14. Deployment and runepad cutover (2026-12-15)

- **Proxmox user.** `orcjo@pve`, with token `orcjo@pve!orcjo` (privsep 0: the token has the
  user's rights), has only these rights:
  - role `OrcJo` on `/pool/orcjo`: VM.Allocate, VM.Audit, VM.Clone, VM.Config.Options,
    VM.PowerMgmt, VM.GuestAgent.Audit, VM.GuestAgent.FileWrite. The templates are in the pool too.
  - `PVEDatastoreUser` on `/storage/local-zfs`.
  - `PVESDNUser` on `/sdn/zones/localnetwork`.
  - role `OrcJoNodes` (Sys.Audit) on `/nodes`, to read free memory per node.

  The full cycle works with these rights: clone, tag, start, guest-agent write and destroy.
  Clones go to pool `orcjo`, so `VM.Allocate` on the pool is enough for new VMIDs.
- **Service VM.** `orcjo` was made by `deploy/create-vm.sh` (Ubuntu 24.04, 1 GB, 2 vCPU, VLAN 2,
  `onboot=1`). `deploy/install.sh` installs the binary, config, secrets (`/etc/orcjo/orcjo.env`,
  mode 0600) and `deploy/orcjo.service` (DynamicUser, sandboxed). The binary built on Fedora
  runs there: it needs glibc 2.34 at most, and Ubuntu 24.04 has 2.39. The VM cannot resolve the
  `pveN.spyingwind.com` names either, so the config keeps the `resolve` pin (dropped on 2026-12-16,
§16).
- **Cutover.** The Windows pool also serves `windows-vm`. The persistent runner `win-runner`
  (Forgejo runner 5) was deleted, and its libvirt VM was shut down with autostart off (it was
  kept for rollback). The runner went first so that the two never competed for a job.
  - Because Windows job VMs are new each time, runepad's `C:\ols` cache is whatever the template
    had at build time. A change to `OLS_VERSION` costs about 30 s per job until template 9200 is
    rebuilt.
  - The Windows pool has `max = 1`, the same as `win-runner`.
- **Forgejo token.** The service has a dedicated token with scope `write:admin` only. The user
  created it, because Forgejo issues tokens only to a password login. The admin token used by
  the spikes is no longer on the service VM.

## 15. Jobs cancelled before pickup (2026-12-15) ✅

**Problem.** A job can be cancelled after OrcJo has made its VM but before the runner takes it.
This happens, for example, with runepad's `windows.yml`, whose `concurrency` setting cancels
superseded runs. `forgejo-runner one-job --handle H --wait` then polls for ever (tested with a
local runner: "received no task, trying again" every 2 s). The VM stayed up until `max_lifetime`
(3 h), and with `max = 1` that blocked the Windows pool.

**Detecting it.** The job-status endpoint, `GET /repos/{owner}/{repo}/actions/jobs/{id}`,
needs `read:repository`, which the service token doesn't have. Runner status works instead. I
measured it on Forgejo 17 with a local runner:

- A runner in a job whose step printed nothing for 75 s was `active` at every 5 s sample. Its
  regular status reports keep it active.
- A runner waiting for a job that had been cancelled was `idle`.

**Rule.** If a VM's job is no longer in the waiting list and its runner has been `idle` for
`IDLE_GRACE` (60 s) in a row, nothing will run there: the job was cancelled, or another runner
took it. The VM is destroyed at any age. `stuck_reason` in `model.odin` holds the decision, with a
table test. The daemon keeps the idle observations in memory; after a restart they start again,
so the grace period starts over.

**End-to-end test.** I dispatched a job and cancelled it while its VM was booting. OrcJo
delivered the job 17 s after launch, then destroyed the VM and deleted the runner 68 s later.

**With `read:repository`.** The user then gave the service token `read:repository`. Job VMs are
now also tagged `j-<job id>;rp-<repository id>`. When a VM's runner is idle and its job has left
the waiting list, OrcJo looks up the repository's name (`GET /repositories/{id}`, cached) and the
job's status (`GET /repos/{owner}/{repo}/actions/jobs/{id}`). If the job is over (`cancelled`,
`success`, `failure` or `skipped`), the VM is destroyed at once. If the job is running, another
runner took it, and the 60 s idle rule still applies. The idle rule also covers VMs without the
new tags and tokens without the scope. The same test then took 13 s from delivery to destroy, and
a normal job (run 16) still succeeded.

## 16. Every runs-on label on Windows; Proxmox endpoint fallback; templates on every node (2026-12-16) ✅

**Windows labels (#2).** `bootstrap.ps1` wrote only `job.json`'s `label` (the first `runs-on`
label) into the runner config, so a job with `runs-on: [windows-vm, gpu]` got a runner without
`gpu`. It now writes one `'<label>:host'` entry per item of `labels` (falling back to `label`), as
the Linux bootstrap does. Labels are single-quoted in the YAML and control characters are refused;
the handle must match `[A-Za-z0-9-]+` before it reaches `cmd.exe`. Template **9201** on pve3 was
built with it (`build.sh all pve3 9201`, 14 min) and production switched to it; 9200 is kept for
rollback. `quonic/orcjo-test`'s `spike-windows.yml` now runs on `[orcjo-win2025, windows-vm]`:
run 17 (job 4656) was delivered 20 s after it was queued and succeeded.

**Proxmox endpoints (#4).** `[proxmox] url` takes a list. A request goes to the endpoint that
last answered. On a 5xx, or a transport error that sent nothing (no connection, DNS, TLS), it
moves on to the next, and the endpoint that answers is remembered for later requests. A GET also
moves on after a timeout midway; a write does not, since the node may have acted on it. If all
fail, the first error a node answered with is returned (a real `HTTP 500: ... does not exist`, not
a later "can't connect"). Tested against the cluster with a dead address and an unresolvable name
ahead of pve3: the first call took 1.1 s and the next went straight to pve3 (8 ms).

**DNS.** The `pveN.spyingwind.com` names (and the short `pveN`) now resolve on the workstation and
on the service VM, so production dropped its `resolve` pin and lists pve3, pve1 and pve2. URLs
must use the full names: the certificates don't cover `pveN`, so `https://pve1:8006/` fails TLS.

**Templates on every node.** Linked clones are node-local, so with templates only on pve3 jobs
stopped while pve3 was down, even with the API answering elsewhere. Each node now has both:

| node | Ubuntu | Windows |
|------|--------|---------|
| pve3 | 9101 | 9201 |
| pve1 | 9102 | 9202 |
| pve2 | 9103 | 9203 |

9102 and 9103 were built from template 999 on pve1 (`ubuntu-template/build.sh pve1 999 9102 pve1`,
then `… 9103 pve2`, which migrates the clone before first boot), about 2.5 min each. pve1's
vendor snippet was the pre-mailbox one from 9100, and pve2 had none; both now have the repo's.
The Windows ISOs were copied from pve3 (checksums match), and 9202/9203 were built one after the
other (the build state in `~/.local/share/orcjo-win` is shared), 15 and 19 min. 9203's first
provision stopped on a Git installer whose SHA-256 didn't match; the same URL hashed correctly
here, so the download was damaged, and `build.sh provision pve2 9203` then `finalize` finished
it. Template 9200 was deleted.

Each template ran a job with the production config narrowed to it (runs 1846, 1847, 1849, 1850;
the Windows runs on `[orcjo-win2025, windows-vm]`). Rebuilding a template now means rebuilding it
on all three nodes.

**Bursts.** `pick_template` takes the node with the most free memory, from a node list read once
per poll. A new clone uses no memory until it boots, so every job launched in one poll went to the
same node. Each pick now counts the template's `maxmem` against its node.

[fj17]: https://alternativeto.net/news/2026/10/forgejo-17-0-adds-workflow-webhooks-and-job-summaries/
[keda]: https://keda.sh/docs/2.20/scalers/forgejo/
[neo]: https://github.com/neodymium6/forgejo-ephemeral-runner
[ultimaterex]: https://github.com/ultimaterex/forgejo-runner-k8s
[garm]: https://github.com/cloudbase/garm
[fc]: https://code.forgejo.org/forgejo/runner/pulls/1382
[ccchh]: https://git.hamburg.ccc.de/CCCHH/forgejo-runner-pve-ubuntu-latest
[pve-linked]: https://forum.proxmox.com/threads/api-created-vm-template-doesnt-support-linked-clones.157434/
[pve-packer]: https://forum.proxmox.com/posts/872990/

Other sources: [Forgejo Actions security (ephemeral runners)](https://forgejo.org/docs/latest/admin/actions/security/),
[Runner registration](https://forgejo.org/docs/latest/admin/actions/registration/),
[Forgejo v15.0 release](https://forgejo.org/2026-04-release-v15-0/),
[PVE qm docs](https://pve.proxmox.com/pve-docs/qm.1.html),
[PVE 9.1 OCI in LXC](https://www.virtualizationhowto.com/2025/11/proxmox-ve-9-1-launches-with-oci-image-support-vtpm-snapshots-and-big-sdn-upgrades/).

## 17. Warm pools (2026-12-16, #3)

Implemented as decided in #3; README "Warm VMs" describes the behaviour. Notes on the code:

- Warm VMs are tagged `orcjo-warm;p-<pool>;t-<template vmid>`. A refill thread clones, tags,
  starts and returns; the main loop pings the guest agent of a warm VM once it is older than
  `boot_timeout`, and remembers the answer. A job may take a warm VM that is still booting.
- **Job age.** A formerly warm VM's uptime includes its wait, so assignment adds `a-<unix time>`
  and reaping measures `assign_timeout` and `max_lifetime` from that.
- **Single assignment.** The main loop alone chooses a warm VM for a job and records it in the
  launch map before the launch thread starts (rather than under `clone_mu`, which only launch
  and refill threads take). The tick snapshots launches and refills before listing VMs, and a
  warm VM a job took is not offered again for 30 s, even if the VM list still shows its warm
  tags (it still counts as warm, so no replacement is cloned for it).
- **Stale status.** `cluster/resources` refreshes VM status about every 10 s, so a warm VM just
  started is listed as `stopped`. A warm VM listed as stopped is checked with `status/current`
  before it is destroyed.
- **Failures.** Retag fails: the runner is deleted, the VM stays warm, and the job waits the
  usual 60 s. A warm VM found not running, or a failure after retag: the VM is destroyed (or left
  to the next poll) and the job is retried on the next poll without the 60 s backoff. A failed
  refill holds off that pool's refills for 60 s.
- Delivery logs say `warm` or `cold clone`. The jobs API gives no queue time, so the logged time
  is from OrcJo picking the job up to delivery.

Cluster test (2026-12-16, `warm = 1` on the ubuntu pool; the service on VM 121 stopped and this
branch run from the workstation with the production config):

| Case | Picked up → delivered | Result |
|---|---|---|
| One job, warm VM | 1.5 s (≈3 s after dispatch) | success |
| Two jobs at once | warm: 1.5 s; cold clone: 19.5 s | warm success; cold: see below |
| Job retried after its cold VM was destroyed | warm: 1.4 s | success |
| Restart with `[orcjo] warm = off`, `--once` | warm VM destroyed on the first poll | |

A warm VM is cloned and started in about 3.2 s, and a replacement is started as soon as a job takes one.
Bugs found by the test and fixed: the launch thread read the warm VM's node name from memory
the main loop had freed, and a just-started warm VM listed as `stopped` was destroyed while running
(see "Stale status" above).

**Template race (not warm pools; affects cold clones).** In the cold clone, the bootstrap took the mailbox
at 17:37:39 and blocked in `cloud-init status --wait`. At 17:38:12 cloud-final ran
`systemctl restart orcjo-bootstrap.service` (needrestart after apt), which killed it and wiped
`/run/orcjo` (`RuntimeDirectory=`). The new instance waits forever for a mailbox that already
came, so the VM idles until `assign_timeout`. A warm VM is past cloud-init when a job comes, so
it doesn't hit this race. Fixed in the template (#9, §18).

Test lesson: never run a second OrcJo against the same cluster; two daemons fight (each trims
the other's warm VMs and refills, in a clone/destroy loop). A refill killed between clone and
tag leaves a VM with the template's tags (`orcjo;template`) that no OrcJo run will remove; the
same was already true of a cold launch killed at that point.

## 18. Ubuntu bootstrap survives needrestart; templates 9111–9113 (2026-12-16, #9) ✅

**Cause.** PVE's `ciupgrade` is on unless set, so each clone's first boot runs `apt upgrade` in
cloud-final, and needrestart then restarts services whose binaries changed, including
`orcjo-bootstrap.service`. What happens depends on the moment:

- The bootstrap holds a delivered job (it has moved the token and waits in `cloud-init status --wait`):
  it is killed, `RuntimeDirectory=` wipes `/run/orcjo`, and the new instance waits forever for a
  mailbox that already came. The job stays waiting until `assign_timeout` (#9).
- The bootstrap is still waiting: the killed instance's `EXIT` trap runs `poweroff`, so the VM
  stops before or just after delivery.

**Fix.** The vendor data adds `/etc/needrestart/conf.d/orcjo.conf`:
`$nrconf{override_rc}{qr(^orcjo-bootstrap\.service$)} = 0;`. `build.sh` checks that it exists.
Tested in a clone of 9111 by reinstalling `bash` (so the bootstrap's bash is outdated) with
`NEEDRESTART_MODE=a`. With the rule, needrestart lists the bootstrap under "Service restarts
being deferred", and the bootstrap (same PID) and a marker file in `/run/orcjo` survive. With the
rule removed, it restarts the bootstrap, which powers the VM off.

**Templates.** Built from 999 alongside the old ones. The old ones were kept for rollback until
the new ones had run in production, then deleted the same day:

| node | new | old (deleted) | build |
|------|-----|----------------|-------|
| pve3 | 9111 | 9101 | 4 min |
| pve1 | 9112 | 9102 | 2.5 min |
| pve2 | 9113 | 9103 | 5.5 min (migrate first) |

Production now lists 9111, 9112 and 9113. Three jobs dispatched together went to pve3 and pve2
(runs 27–29), and one with the config narrowed to pve1 (run 30). All succeeded, delivered 17–22 s
after pickup.

**`ciupgrade=0`.** Set on 9111–9113 afterwards (PVE allows it on a template; no rebuild), and
`build.sh` now sets it when it converts a template, after the build's own upgrade. Clones skip
`apt upgrade`, so needrestart has nothing to restart at all, `qemu-guest-agent` included. In a
test clone of 9111, cloud-init finished 9.8 s after boot with no apt run (the newest apt history
entry is the template build's). Runs 31 and 32 were delivered 16.8 s and 19.0 s after pickup, the
same as before, since that wait is the guest agent. The jobs finished sooner, though, because the
bootstrap waits for cloud-init before it starts the runner: delivered → VM destroyed took 6–11 s,
against 18–21 s for runs 27–29. The rule from #9 stays, for any apt run later.

## 19. Provider interface (2026-12-16, #6, part 1)

The daemon no longer calls the Proxmox client directly. A `Provider_Type` (`src/provider.odin`)
lists what the daemon needs from a platform:

- list machines, nodes (optional) and a new id;
- create a tagged, stopped machine from a template;
- start, stop, destroy and read the status of a machine;
- set its tags (optional; without it there are no warm machines);
- ping its agent and write a file into it.

Proxmox is the first implementation (`src/provider_proxmox.odin`), and a fake provider runs
whole daemon ticks in unit tests: a cold launch and its reap, a warm handout, and a provider
that can't be listed. `docs/providers.md` explains how to add a provider.

Decisions for #6, in brief:

- One central daemon drives every provider.
- libvirt is driven through `virsh`/`qemu-img` subprocesses, with Ubuntu guests first; Windows
  is #13.
- Podman is for trusted repositories only, with a runner image built from this repository,
  rootless.
- A label may be served by pools on several providers, and a job overflows from one to the next
  when the first is full.

Changes that matter when upgrading:

- **Config.** `[proxmox]` is now `[provider.NAME]` with `type = proxmox` and the same keys. A
  pool names its `provider`, which may be left out when there is only one. An old config is
  refused with a message that says so.
- **Tags.** The tag strings are unchanged, so VMs made by an older OrcJo are still recognised.
  Template ids in warm tags are strings now (`t-9111` reads the same).
- **Machine keys.** Logs name machines as `<provider>/<id>`, for example `vm pve/131`.
- **A provider that can't be listed** no longer stops the whole tick. Its pools neither reap
  nor launch, other providers carry on, and the orphan-runner sweep waits until every provider
  can be listed.
- **Proxmox clone.** The clone is now tagged inside the clone lock, in `create`, and a clone
  that could not be tagged is destroyed there.

**Live test (2026-12-16).** Prod was stopped, and the branch ran on the workstation with the
migrated prod config.

| Job | Run | Path | Delivered | Result |
|---|---|---|---|---|
| 4680 | 34 | Cold clone of 9113 on pve2 (`vm pve/101`) | 16.9 s | success |
| 4681 | 35 | Warm VM `pve/101` (tag `t-9113`) | 1.5 s | success |

Both jobs were reaped when the VM powered off. After job 4681 took the warm VM, the pool
cloned a replacement in the same tick (`pve/104`), which `warm = off --once` then removed. The
timings match the old code (sections 17–18). No VMs or runners were left behind.

The prod config (`orcjo-deploy/orcjo.ini`) is migrated to `[provider.pve]`, with a backup in
`orcjo.ini.bak-2026-12-16-preproviders`. VM 121 still runs the old binary with its old
`/etc/orcjo/orcjo.ini` until this is deployed.

## 20. Podman provider and label overflow (2026-12-16, #6, part 2) ✅

**Remote access.** The daemon on VM 121 needs the rootless socket of a user on `ama`. Serving
the API on a TCP port would hand control of that account to the network, so OrcJo runs `ssh -L <local socket>:<remote socket> host cat` and
points curl at the local socket. The child's stdin is a pipe that OrcJo holds: when OrcJo ends,
even by `kill -9`, `cat` sees the end of the pipe and ssh exits. The key is limited to
`restrict,port-forwarding,command="cat"`.

**Trust.** A pool has a `repos` list instead of a narrower Forgejo scope. Runners are launched for
one job handle, so a global runner only ever runs the job OrcJo chose, and the service token needs
no new permissions. A user's repositories are also not an organization, so `org:` scopes would not
cover `quonic/*`. The repository's name is looked up for each job; if that fails, the pool does not
take the job.

**Jobs in several scopes.** The same waiting job is in the lists of its repository, its owner and
the instance. With pools in more than one of those scopes, the old scheduler could launch it
twice in one tick. Jobs are now merged by handle first.

**Live test.** Two daemons on one Forgejo delete each other's runners in the orphan sweep. To leave
production running, this used a throwaway Forgejo 17.0.2 container on the workstation, with OrcJo
on the workstation and the containers on `ama` (Podman 5.8, SELinux enforcing). Pools `a` and `b`
shared a label, with `max = 1` each.

| Case | Result |
|---|---|
| 3 jobs at once | `a` took one and `b` the next; the third ran when `a` was free. All succeeded |
| Delivery | 0.2 s after pickup (Proxmox: about 17 s cold, 1.5 s warm) |
| Job of a repository not in `repos` | Stayed waiting; no container was made |
| ssh killed during a job | Tunnel back in the next tick; job succeeded |
| `kill -9` of OrcJo during a job | ssh exited too; the restarted OrcJo reaped the container. Job succeeded |
| Image missing in `a` | Launch failed, and after the 60 s retry delay the job ran in `b` |
| Host unreachable | Logged once; the provider's pools pause |
| Job cancelled while running | Container stopped 65 s later (see below) |
| Same sandbox as `orcjo.service`, key as a systemd credential | Tunnel came up |

After a cancel, Forgejo deletes the ephemeral runner, and forgejo-runner 13.3 retries its final log
upload for about a minute before it exits. The slot stays taken until then.

Found in production: the list request failed with "Empty reply from server" three times in 25
minutes. The API service ends after 5 idle seconds and OrcJo polls every 5, so a request sometimes
met it on its way out. `provider-host.sh` now sets `service_timeout = 0`.

From inside a container, services on the loopback of `ama` (llama-swap) can't be reached. Its ssh
port can, through `host.containers.internal`.

## 21. libvirt provider (2026-12-16, #6, part 3) ✅

**A user's own libvirt.** On `ama` the VMs belong to the same unprivileged `orcjo` user as the
containers (`qemu:///session`), with the same forward-only key. Nothing OrcJo holds gives root
there. libvirt normally starts a user's daemons only for local clients, so `provider-host.sh` runs
them as user services: `virtqemud`, `virtstoraged` and `virtproxyd`, which offers both on one socket.

**Loopback leak.** passt maps the gateway's address, as the VM sees it, to the host's loopback.
From a job VM, `<gateway>:8081` was the llama-swap that listens on 127.0.0.1 of `ama`. libvirt has
no setting for this. A `passt` wrapper, first in the daemons' PATH, adds `--no-map-gw`, and
`--dns-forward 169.254.1.1` because the host's resolver is also on its loopback. Probed again from a
VM: 8081, 6379, 631 and 4330 are closed at the gateway; DNS and HTTPS work. Podman's containers
were closed already.

**Overlays.** libvirt's `<transient shareBacking='yes'/>` disks looked simplest, but with two VMs at
once the second failed with "Permission denied" on the shared image (cause not established). Instead,
each VM gets a volume in a storage pool, with the template's disk as its backing store. Several VMs
at once work that way, and OrcJo needs nothing but the socket. The domain is defined before its volume is made: it carries the tags, so if OrcJo dies in between, the
reaper removes both. On removal the volume goes first, for the same reason.

**virsh.** `list` runs `virsh list` and one `dumpxml` of all domains. A domain that can't be read
fails the whole list, unless it is gone: taking it for "not ours" could start a job twice. The runner
token goes to virsh's stdin, since arguments are visible to other users. stdin is a memfd: the first
version filled a pipe before starting the command, which blocked when the kernel gave it a small
one (a user with many open pipes gets those).

**Live test.** Like section 20: throwaway Forgejo, OrcJo on the workstation, VMs on `ama` (libvirt
12, Fedora, SELinux enforcing), `max = 3`, `warm = 1`.

| Case | Result |
|---|---|
| 3 jobs at once | Warm VM: delivered in 0.2 s. Two cold clones: 8.4 s and 8.5 s. All succeeded |
| Clones | Started 0.2–0.8 s after the decision; own host names and machine IDs |
| ssh killed during a job | Tunnel back in the next tick; job succeeded |
| `kill -9` of OrcJo, then `virtqemud` restarted, during a job | Job succeeded; the new OrcJo reaped the VM |
| Job cancelled while running | VM powered off after about 80 s (forgejo-runner's retries, section 20) |
| Template missing | Logged; no VM or runner left |
| VM whose job was never delivered (OrcJo stopped mid-launch) | Reaped after `assign_timeout`, and the job ran |
| `orcjo.service` on Ubuntu 24.04, `virsh` 10.0 | Works in the sandbox; cold job delivered in 10.3 s |

Not tested: `mode = system`, and overflow between providers of different types in one daemon.

## 22. Templates for Ubuntu 26.04 and 26.10, Fedora 45 and Arch (2026-12-16)

`templates/linux/` replaces `spikes/ubuntu-template` and `spikes/libvirt-template`. One cloud-config
and two build scripts (Proxmox, libvirt) make every distro's template from the distro's own cloud
image, and `images/Containerfile` makes every distro's container image. The Proxmox build no longer
needs template 999: it downloads the image on the node.

What each distro needed:

- **Ubuntu 26.04 and 26.10 on Proxmox: a two-minute boot.** PVE's cloud-init data names the NIC
  `eth0`. The dracut initramfs already has it up as `ens18`, so renaming it fails ("busy"), and
  `systemd-networkd-wait-online` waits two minutes for an `eth0`. The template boots with
  `net.ifnames=0`, so the NIC is `eth0` all along. Only the template build's first boot still waits.
- **Fedora: the guest agent.** SELinux keeps `qemu-ga` out of `/run/orcjo` and from running most
  commands. Its domain alone is made permissive (`typepermissive virt_qemu_ga_t`), and a drop-in
  starts it without Fedora's list of allowed commands.
- **Fedora on libvirt: wrong host name.** With its data in the SMBIOS serial number, cloud-init does
  everything in its first stage, before D-Bus is up, and `hostnamectl` fails there. `dsmode=net` in
  the serial number moves the work to the second stage. The first test runs were green all the
  same, with the template's host name and a failed `cloud-init-main.service`.
- **Arch: 38 seconds waiting for NTP.** Its image enables `systemd-time-wait-sync`, which is masked
  now. Its image also has no `hostname` command.
- **Agent restarts during the build.** The agent may be up before the cloud-config has run, and is
  restarted by it, which loses a command in progress. The build polls for
  `/etc/orcjo/template-ready`, the cloud-config's last step, instead of for the agent.

The VM templates now have the same tools as the containers (bzip2, file, rsync, unzip, wget, zstd),
and a build fails if one is missing.

**Tests.** `distros.yml` in the test repository runs one job per label. It checks the distro, the
user, the host name, the tools, a git clone over HTTPS and, on VMs, that no systemd unit has failed.
With one pool per node and distro (`max = 1`, shared labels), three runs at once overflowed across
all nine production templates on Proxmox. All 27 jobs passed, and so did a run with Ubuntu 26.10 on
every provider.

| Boot to multi-user, clone | Proxmox | libvirt |
|---|---|---|
| Ubuntu 26.04 | 9.3 s | 6.3 s |
| Ubuntu 26.10 | 9.7 s | 7.4 s |
| Fedora 45 | 8.6 s | 7.3 s |
| Arch | 14.5 s | 10.6 s |

**Production** has Ubuntu 26.04 (9121 on pve3, 9122 on pve1, 9123 on pve2), Fedora 45 (9131, 9132,
9133) and Arch (9141, 9142, 9143), also as libvirt domains and container images on `ama`. Ubuntu
26.10 has templates (9151 on pve3, and on `ama`) but no pool. The 24.04 pools and templates (9111,
9112, 9113, and those on `ama`) are deleted.

**Renaming or removing a pool** destroys its running job VMs when OrcJo restarts ("pool no longer
configured"). Do it when no job is running.
