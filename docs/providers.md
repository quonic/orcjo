# Providers

A provider is where OrcJo's job machines come from: a Proxmox VE cluster, a libvirt host, a
Podman host. The daemon (`src/orcjo.odin`) decides which machines to make, keep and destroy. A
provider carries out those decisions on one kind of infrastructure and does nothing else. The
scheduler, the reaper, warm pools and the Forgejo side are shared by every provider.

| Type | File | Status |
|---|---|---|
| `proxmox` | `src/provider_proxmox.odin` | Supported |
| `podman` | `src/provider_podman.odin` | Supported |
| `libvirt` | `src/provider_libvirt.odin` | Supported |
| `fake` | `src/provider_fake_test.odin` | Unit tests only; the smallest complete example |

## Configuration

Each `[provider.NAME]` section creates one provider. NAME may use `a-z`, `0-9` and `-`, and
`type =` names the provider type. Each pool names its provider with `provider = NAME`. When
only one provider is configured, a pool may leave out `provider`. A pool's `templates` use the
provider type's syntax.

```ini
[provider.pve]
type = proxmox
url = https://pve1.example.com:8006/
token_id_env = PROXMOX_TOKEN_ID
token_secret_env = PROXMOX_TOKEN_SECRET

[pool.ubuntu]
provider = pve
labels = orcjo-ubuntu-26.04
templates = pve1:9121
```

## Linux templates

The same scripts build the templates for every distro, from the distro's own cloud or container
image. Each template has forgejo-runner, the mailbox bootstrap, git, curl, jq and Node.js, which
JavaScript actions such as `actions/checkout` need. Jobs run as the user `runner`, who has no root
rights. VM templates also have rootless Podman, so a job can bring the packages it needs in an
image: with `container:` and `services:`, or with `podman` in its steps. The job containers of a
Podman provider don't have it.

| Distro | Argument | Notes |
|---|---|---|
| Ubuntu 26.04 LTS | `ubuntu-26.04` | |
| Ubuntu 26.10 | `ubuntu-26.10` | Interim release, supported for nine months |
| Ubuntu 24.04 LTS | `ubuntu-24.04` | |
| Fedora 45 | `fedora-45` | SELinux enforcing, except for the guest agent |
| Arch | `arch` | Rolling; rebuild it often (see below) |

```sh
NET=bridge=vmbr0,tag=2 templates/linux/build-proxmox.sh root@pve1 9132 fedora-45   # per node
templates/linux/build-libvirt.sh root@box fedora-45     # the domain orcjo-fedora-45
images/build.sh root@box fedora-45                      # localhost/orcjo-runner:fedora-45
```

**GPU.** On a Proxmox node with a GPU, `VGA=virtio-gl` makes a template whose VMs share it through
virgl (OpenGL 4.3 with Mesa). The node must have `libgl1`, `libegl1` and `/dev/dri/renderD128`;
without them the VMs don't start. Give these templates a pool and a label of their own. Jobs that
use `container:` get `/dev/dri` too. Workflows can't ask for it themselves, since the runner
ignores `--device` in `options`.

```sh
VGA=virtio-gl SUFFIX=-gpu templates/linux/build-proxmox.sh root@pve1 9161 fedora-45
```

A build takes a few minutes and upgrades every package. Clones don't upgrade anything, so
rebuild the templates now and then for security updates. Arch's mirrors only keep the newest
packages, and installing one on an old system without upgrading the rest can break it, so
an Arch template is best rebuilt every week or two.

To add a release, add its cloud image to `templates/linux/distro.sh` and, if the pattern in
`images/build.sh` does not cover it, its container image there. What one distro needs and the
others don't is in `templates/linux/cloud-config.yml`, with the reasons.

## Windows template

One template, Windows Server 2025 Standard with Desktop Experience, built the same way for Proxmox
and libvirt by the scripts in `templates/windows/`. The build installs Windows from the evaluation
ISO with an answer file, the virtio drivers and the QEMU guest agent, then the toolchain that
runepad's jobs need (Git, Node.js, the Visual Studio Build Tools, Odin), forgejo-runner and the
mailbox task. Windows logs Administrator on automatically, and the task runs the runner in that
session, so tests can open windows. Windows' own background work (Automatic Maintenance, Windows
Update, the Store) is off in the job VMs: rebuild the template for updates. The evaluation licence
runs for 180 days.

Last, the build waits for Windows to settle and generalizes it with sysprep. Every job VM then
boots into Windows' specialize and OOBE passes (`sysprep.xml.in`) and gets a SID and a computer name
of its own before the automatic logon. That makes a VM take about two minutes from power-on to
its job instead of seconds; warm VMs keep it out of a job's wait. Give a Windows pool
`os = windows` and `boot_timeout = 600`.

```sh
templates/windows/build-proxmox.sh all pve3 9207     # from the repo root; one node at a time
templates/windows/build-libvirt.sh all root@box      # the domain orcjo-win2025
```

`build-proxmox.sh` expects the Windows and virtio-win ISOs on the node already.
`build-libvirt.sh` copies them to the host. Each script's header lists its stages and settings.

## libvirt

Each job gets its own QEMU/KVM virtual machine. OrcJo drives libvirt with `virsh`, so install that
where OrcJo runs (`libvirt-clients` on Debian and Ubuntu). A template is a shut-off domain with one
disk. A job VM is a copy of the template's definition, and its disk is a qcow2 overlay on the
template's, so cloning takes well under a second and the template is never written to. Memory and
CPUs are the template's. `ORCJO_ID` anywhere in the template's definition becomes the VM's name; the
Linux templates pass it to cloud-init as the host name and instance ID.

**Network.** VMs of an unprivileged user go through passt. They can reach your LAN and the
Internet, like the host itself, and nothing can connect to them. passt normally also lets a VM
reach services on the host's loopback. `provider-host.sh` turns that off with a wrapper
(`~orcjo/libexec/passt`), because libvirt has no setting for it. If you set up a host in another
way, see to this yourself.

**System mode.** With `mode = system` and the socket of the host's own libvirt, OrcJo can use
bridged networks, but its key then controls every VM on that host, and is as good as root there.
This mode has not been tested.

**Limits.** A template must have exactly one file-backed disk and no TPM. It may boot with BIOS or
UEFI firmware; a UEFI VM starts with fresh firmware variables of its own, so the template's system
must boot without its boot entries, as Windows and the Linux cloud images do. To replace a
template, build one with a new name, change `templates`, and remove the old one once no VM uses it
(`virsh undefine --nvram`, then its disk image).

## Podman

Each job gets its own container, with limits on memory, CPUs and processes. The container's
image has the same mailbox bootstrap as the VM templates. OrcJo uses the Podman REST API on the
host's Unix socket.

**Who may use it.** Containers share the host's kernel, which is a weaker wall than a VM. A pool
must therefore name the repositories it trusts in `repos`, or have an `org:` or `repo:` scope.
That trusts everyone who can run a workflow in those repositories, which includes pull requests
from forks once they are approved to run. Job containers can reach the host's network: your LAN,
and services on the host that listen on all addresses (but not those on its loopback).

**Limits.** There are no warm containers, because a container's labels can't change after it is
made. Jobs run straight in the container, so workflows can't use `container:` or `services:`;
those need a pool of VMs.

## Setting up a libvirt or Podman host

The host needs systemd, sshd, and Podman 4 or later, or libvirt with QEMU/KVM and
[passt](https://passt.top/). One host can serve both.

```sh
ssh-keygen -t ed25519 -N '' -f orcjo_ssh_key                        # OrcJo's key for this host
deploy/provider-host.sh root@box orcjo_ssh_key.pub podman libvirt   # or only one of them
images/build.sh root@box ubuntu-26.04           # podman: localhost/orcjo-runner:ubuntu-26.04
templates/linux/build-libvirt.sh root@box ubuntu-26.04   # libvirt: the domain orcjo-ubuntu-2604
```

`provider-host.sh` makes an unprivileged user `orcjo`, which owns the containers and VMs, and
prints each socket's path for `url`. OrcJo runs `ssh` to forward that socket, so no port is
opened, and starts `ssh` again if it ends. The key can only forward connections; it gives no
shell. Whoever holds it can still run any container or VM as the host's `orcjo` user, so treat it
as a secret. Rebuild the image and the template now and then for security updates.

**When OrcJo runs as a service,** it has no home directory, so give it the key as a systemd
credential and an `ssh_config` with absolute paths:

```ini
# /etc/systemd/system/orcjo.service.d/ssh.conf
[Service]
LoadCredential=ssh_key:/etc/orcjo/ssh_key
```

```
# /etc/orcjo/ssh_config   (ssh_config = /etc/orcjo/ssh_config in the provider's section)
Host box
	HostName 192.0.2.30
	User orcjo
	IdentityFile ${CREDENTIALS_DIRECTORY}/ssh_key
	IdentitiesOnly yes
	UserKnownHostsFile /etc/orcjo/known_hosts
	StrictHostKeyChecking yes
```

Use one provider section per host, user and type. Two sections (or two OrcJos) on the same socket
would each treat the other's machines as their own.

## What a provider must do

A provider type is a `Provider_Type` value (`src/provider.odin`). It has a name, a config
reader, a template parser and the procedures below. Each procedure takes the `^Provider`,
whose `data` field holds the state that `open` returned.

| Procedure | Purpose |
|---|---|
| `open(section)` | Read the provider's config section (`section_get`, `section_list`, `section_int`, `section_secret`) and return its state. Make no contact with the platform here. |
| `parse_template(s)` | Parse one entry of a pool's `templates` list into a `Template{node, id}`. |
| `list()` | Return every machine the provider can see: id, node, status, uptime, tags, whether it is a template, and its memory. |
| `nodes()` | Optional. Return the nodes with their free memory, for placement. If this is nil, a pool uses its first template. |
| `new_id(pool)` | Choose the id for the next machine. The id does not have to be reserved. |
| `create(req)` | Make a **stopped** machine from `req.template` with id `req.id` that **already carries** `req.tags`. |
| `start`, `stop`, `destroy` | Power the machine on, power it off at once, and remove a stopped machine with its disks. |
| `status(node, id)` | Read one machine's state directly. The `list` result may lag behind. |
| `set_tags(node, id, tags, description)` | Optional. Replace the tags of a running machine. Without it, the provider's pools cannot have warm machines. |
| `agent_ping(node, id)` | Say whether the agent inside the machine answers. |
| `write_file(node, id, path, content)` | Write a whole file inside the running machine. This is how the mailbox is delivered. |

If machines of this type share the host's kernel, set `shared_kernel`. The config then refuses
pools that don't name the repositories they trust.

### Rules

- **Tags are the only state.** OrcJo keeps no database. Every OrcJo machine carries a tag
  string, for example `orcjo-job;p-ubuntu;h-<handle>;r-<runner>;j-<job>;rp-<repo>`
  (`src/model.odin`). The provider stores it with the machine and `list` returns it
  unchanged. Store it however the platform allows: PVE tags, libvirt domain metadata or
  container labels. OrcJo never asks a provider to interpret the string.
- **Leave no untagged machine behind.** If `create` fails after it has made something, it
  removes that machine itself. A machine without tags is invisible to OrcJo and would never be
  cleaned up.
- **Ids are strings,** unique within the provider and stable for the machine's life. Inside
  the daemon a machine is `<provider name>/<id>`.
- **Expect concurrency.** Launch and warm-refill threads call procedures at the same time.
  `new_id` and `create` are only ever called together, under one lock per daemon.
- **Memory:** return strings and slices allocated with `context.temp_allocator`; the caller
  frees them. Allocate the state from `open` with `context.allocator`. It lives as long as the
  process.
- **Errors** are returned as strings ready to log. An empty string means success. `open`
  errors start with `config: [provider.NAME]`.
- **Statuses** are `"running"` and `"stopped"`. A machine whose job has ended must power
  itself off and show up as stopped, which is how the reaper notices that the job is over.

### The mailbox

The guest image waits for two files: the runner token (`/run/orcjo/token`, or
`C:\orcjo\token` on Windows) and then `job.json` (`/run/orcjo/job.json`). OrcJo writes them
with `write_file` once `agent_ping` answers. The guest then runs `forgejo-runner one-job` and
powers off. Every provider uses the same bootstrap. See `templates/linux/` and
`templates/windows/`.

## Adding a provider

1. Create `src/provider_<type>.odin` with a `<type>_provider := Provider_Type{...}` value and
   its procedures. The client code for the platform can go in the same file. Use the
   `http.odin` curl client, or `run_command` (`command.odin`) for CLI tools. `Host_Socket`
   (`tunnel.odin`) reaches a Unix socket on another host.
2. Add `&<type>_provider` to `provider_types` in `src/provider.odin`.
3. Write unit tests for anything that maps platform data to `Machine` values without the
   platform itself, as `test_pve_machines`, `provider_podman_test.odin` and `provider_libvirt_test.odin` do. Daemon
   behaviour is already covered by the fake provider's tests.
4. Document the section's keys at the top of your file and in `orcjo.example.ini`, and add a
   row to the table above.
5. Test against a real host. A good check is one job, cold and warm, that ends in a destroyed
   machine and a deleted runner.
