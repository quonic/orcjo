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
provider type's syntax, or name a definition (see [below](#which-template-a-pool-uses)).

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

### How much memory OrcJo may use

A pool's `max` limits its own machines, but pools that share a host don't know of each other.
`max_memory` in a provider's section is the most memory that all of OrcJo's machines there may have
together:

```ini
[provider.box]
type = libvirt
url = ssh://box/run/user/1001/libvirt/libvirt-sock
max_memory = 48g
```

- With several nodes (Proxmox) the limit is for **each node**, not for all of them together.
- A machine counts with the memory its template gives it (on Podman, with `memory`), from the moment
  OrcJo decides to make it until it is destroyed or switched off. Warm machines, failed ones that are
  kept and template builds count too. What is not OrcJo's does not count.
- Without it, OrcJo does not mind how full a node is: it only prefers the one with most free memory. A
  pool's `max` is the limit then.
- A job that does not fit goes to the next pool that can run it, or waits. A template build that does
  not fit waits. The web interface says why, and its Overview page shows how much is in use.
- What waits goes before warm machines: OrcJo makes no new ones where it could run, and destroys idle
  ones if that makes enough room.
- A small job can start while a big one waits for memory, as long as it fits.
- Two sections for the same host (say `podman` and `libvirt`) don't know of each other. Give each its
  own share.

## Which template a pool uses

A pool's `templates` can name templates in two ways:

- **By definition:** `templates = @fedora-45`. The pool uses the newest template that was built
  for `fedora-45`, on every node that has one. When you build a new one, the pool's next machine
  is made from it, and its warm machines are replaced. Nothing in the configuration changes, and
  OrcJo is not restarted. On Proxmox, `pve3:@fedora-45` uses only the templates on node `pve3`.
- **By id:** `templates = pve3:9137, pve1:9138` (Proxmox), a domain name (libvirt) or an image
  (Podman). The pool uses exactly these until you change the configuration.

Both can be in one list. Use an id to keep a pool on an older template while you try a new one.

Every build, by OrcJo or by a script, tags its template with the definition it was built for and
the time:
`orcjo-template;d-<definition>;b-<unix time>`. The tags are PVE tags on Proxmox, an element of the
domain's metadata on libvirt, and the label `orcjo.tags` on a Podman image. The definition is the
distro without dots (`fedora-45`, `ubuntu-2604`, `arch`), plus the `SUFFIX` on Proxmox
(`fedora-45-gpu`), and `win2025` for Windows. Set `DEFINITION` to choose another.

A template only counts once it is finished: the tags are the last thing a build sets. If no
template is built for a definition a pool names, the pool starts no machines, and the Overview and
Templates pages of the web interface say so.

The Templates page shows which templates a newer build has replaced and how many machines are
still made from each. OrcJo removes old templates only for definitions that it
[builds itself](#templates-that-orcjo-builds). Of the others you can remove one there once no pool
uses it and no machine is made from it.

**Templates you already have** get the tags without a rebuild (use the time they were built):

```sh
# Proxmox, for each node's template (keep the tags it has)
qm set 9137 --tags "orcjo;template;orcjo-template;d-fedora-45;b-$(date -d 2026-12-17 +%s)"
# libvirt, as the host's orcjo user
virsh -c qemu:///session metadata orcjo-fedora-45 urn:orcjo:tags --config --key orcjo \
  --set "<tags>orcjo-template;d-fedora-45;b-$(date -d 2026-12-17 +%s)</tags>"
```

A Podman image's labels can't change. Build it again with `images/build.sh`, or make a new image
from the same layers that only adds the label:

```sh
# as the host's orcjo user
echo "FROM localhost/orcjo-runner:fedora-45" | podman build -t localhost/orcjo-runner:fedora-45 \
  --label "orcjo.tags=orcjo-template;d-fedora-45;b-$(date -d 2026-12-17 +%s)" -f - .
```

## Templates that OrcJo builds

OrcJo can build templates itself: Linux ones on Proxmox, libvirt and Podman, and
[Windows ones](#windows-templates-that-orcjo-builds) on Proxmox and libvirt. It builds them on a
schedule, and when someone asks on the Templates page of the web interface. A `[template.NAME]`
section says what to build. NAME is the definition: pools use it with `templates = @NAME`.

```ini
[template.fedora-45]
base = fedora-45
providers = pve, box       ; a template on each
nodes = pve1, pve3         ; Proxmox: on each of these nodes
rebuild = Sun 03:00

[pool.fedora]
provider = pve
labels = orcjo-fedora-45
templates = @fedora-45
```

| Setting | Default | Meaning |
|---|---|---|
| `base` | | The system: a distro, one of the arguments in the table [below](#linux-templates), or `windows-2025`. |
| `providers` | | Where it is built, with commas between. Each provider gets a template of its own. |
| `nodes` | | Proxmox only, and required there: the nodes that get a template. |
| `rebuild` | never | When it is built anew. `7d` or `12h`: that long after the last build. `Sun 03:00`, or `03:00` for every day: at that time by the server's clock. Without it, only when someone asks. |
| `keep` | `1` | How many of the templates that a newer one has replaced stay, on each node. |
| `test` | `on` | Make a machine from the new template before pools use it, and see that it gets ready for a job. `off`: pools use it as soon as it is built. |
| `storage` | `local-zfs` | Proxmox: where the template's disk goes. |
| `net` | `bridge=vmbr0` | Proxmox: the network of the build VM, and so of the job VMs. For VLAN 10: `bridge=vmbr0,tag=10`. |
| `vga` | `serial0`, Windows `std` | Proxmox: the display. `virtio-gl` gives the VMs a GPU (see [below](#linux-templates)). |
| `iso` | `orcjo-windows-server-2025-eval.iso` | Windows: the file name of the installation ISO, which you put on the provider. |
| `updates` | `on` | Windows: install what Windows Update offers before the template is made. |
| `tools` | | Windows: what the template gets besides Git, Node.js and the runner: [tool lists](#tool-lists), with commas between. |
| `provision` | | Windows: the path, on OrcJo's host, of a PowerShell script of yours, for what a tool list can't do. |

**What a build does.** For Linux it is the same build as the scripts': the distro's cloud image with
`templates/linux/cloud-config.yml` on Proxmox and libvirt, and `images/Containerfile` on Podman.
Both are part of the OrcJo program, so a build needs no checkout. A build VM is checked from the
inside before it becomes a template. A new template never replaces the old one in place: it is made
next to it, as a new VM or a new image.

**Then it is tested.** OrcJo makes one machine from the new template, starts it, and waits until it
says that it waits for a job: at most 10 minutes, or 40 for Windows. No runner is registered and
no job runs on it. The machine is removed, and only then does the template take the tags that make
pools use it, from their next machine on. If the machine does not get that far, the build has
failed: its log has what the machine wrote last, the new template is removed, and the pools go on
with the one they have. `test = off` leaves this out. The test finds a template that does not
start or whose bootstrap is broken. It does not know what your jobs need. For that, see
[going back](web.md#going-back-to-the-template-before).

**A template that is due** is built in OrcJo's next poll. A definition whose target has no template
yet is due at once, so a new `[template.NAME]` with `rebuild` starts to build when OrcJo starts
with it. A template that carries the definition's tags counts as its last build, whoever built it.
One build runs at a time on a Proxmox node, a libvirt host or a Podman host.

**Old templates.** For each definition OrcJo keeps the newest template and the `keep` ones before
it, on each node. It removes the others once no pool uses them and no machine is made from them.
That includes templates a script built for the same definition. A template that someone set aside on
the Templates page does not count for `keep`: it goes once there is a newer one in use. With
`keep = 0` there is nothing to go back to.

**When a build fails**, the Overview and Templates pages say so, and the build's page has its log.
The pools go on with the template they have. The schedule tries again after 10 minutes, then
after 20, and so on up to 6 hours. "Build now" on the Templates page does not wait for that. The
build's VM is removed.

**Stopping.** A build's page has a button that stops it. The schedule then leaves that target
alone for an hour. While a build runs, the configuration can't be saved and OrcJo can't be
restarted from the web interface, because a restart ends the build; the Configuration page has a
button that stops every build. If OrcJo ends during a build anyway, the build counts as failed, and
OrcJo removes its VM after the next start.

On Debian and Ubuntu, needrestart restarts services after a library upgrade, and the daily
unattended upgrade is enough for that: an upgrade of libcurl ended a Windows build 12 minutes
before its end. `deploy/install.sh` installs `deploy/needrestart.conf` as
`/etc/needrestart/conf.d/orcjo.conf`, which tells needrestart to leave OrcJo alone. OrcJo then
uses the old library until its next restart. `sudo needrestart -r l` lists `orcjo.service` when
a restart is due: do `sudo systemctl restart orcjo` when no build is running.

**Proxmox needs** two more settings in the provider's section, and more rights for its token:

```ini
[provider.pve]
build_storage = local       ; a storage for ISO images and import content
template_ids = 9300-9399    ; new templates get the lowest free VMID in this range
```

- `build_storage` holds each distro's cloud image (one for each distro, replaced when the distro
  publishes a new one) and, during a build, a small ISO image with the cloud-config. The storage
  must allow the content types "ISO image" and "Import". Best give OrcJo a storage of its own: to
  remove its old cloud images it needs `Datastore.Allocate`, which lets it delete everything on that
  storage.
- The token's rights, beyond what job VMs need (they can do without `VM.GuestAgent.Unrestricted` too,
  but then OrcJo can't read what a failed one wrote): on the pool `VM.Config.Disk`, `VM.Config.CDROM`,
  `VM.Config.CPU`, `VM.Config.Memory`, `VM.Config.Network`, `VM.Config.HWType`,
  `VM.Config.Cloudinit` and `VM.GuestAgent.Unrestricted`; on the build storage
  `Datastore.AllocateTemplate`, `Datastore.Audit` and `Datastore.Allocate`; on `/nodes`
  `Sys.AccessNetwork`, with which the node downloads the cloud image. A Windows build also needs
  `VM.Console` on the pool (see [below](#windows-templates-that-orcjo-builds)).
- The node downloads the cloud image from the distro's site, and the build VM installs packages:
  both need the internet.

**libvirt needs** no more settings. OrcJo has no shell on the host, only libvirt, so the build
differs from the script's in where things are:

- OrcJo downloads the cloud image itself, checks it against the distro's checksum, and uploads it
  to the host. Until it is there, the image is a file where OrcJo runs: in `TMPDIR`, or in
  `/var/tmp` without it. That needs up to 1 GB of room. The systemd unit gives OrcJo a `/var/tmp`
  of its own, which is emptied when the service stops.
- The template is a domain `orcjo-NAME-DATE-TIME`. Its disk is in the provider's `storage_pool`,
  next to the job VMs' disks, and the pool must be a directory (type `dir`), as
  `deploy/provider-host.sh` makes it.
- The VMs get 4 GiB of memory and 2 CPUs, and the network of an unprivileged user's VMs (passt).
  With `mode = system` they are in the host's network `default`; that has not been tested. A
  build's VM runs beside the job VMs, so leave the host room for one more.
- OrcJo downloads the cloud image and the build VM installs packages: both need the internet.

**Podman needs** nothing more. The image is built on the host through its API, as
`localhost/orcjo-runner:NAME-DATE-TIME`.

### What the Proxmox token needs

`orcjo --check` says which of these the token lacks. For job VMs:

- on the resource pool (`/pool/orcjo`): `VM.Allocate`, `VM.Audit`, `VM.Clone`, `VM.Config.Options`,
  `VM.PowerMgmt`, `VM.GuestAgent.Audit` and `VM.GuestAgent.FileWrite`; to read what a machine that
  failed wrote last, also `VM.GuestAgent.Unrestricted`; and `VM.Config.Network`, so that new VMs use
  the DHCP leases of earlier ones ([below](#addresses-of-job-vms));
- on each storage that a template's disks are on: `Datastore.AllocateSpace`;
- on `/nodes`: `Sys.Audit`, to see how much memory each node has free (without it, OrcJo may choose
  a full node);
- on the bridge of the VMs' network (`/sdn/zones/localnetwork/vmbr0`): `SDN.Use`.

To build templates it needs more, which is listed [above](#templates-that-orcjo-builds), and
`Datastore.AllocateSpace` on each `storage` in a `[template.NAME]` section.

### Addresses of job VMs

Every job VM asks the network's DHCP server for an address, and the server holds that address until
its lease ends, long after the VM is gone. With leases of a day, a /24 network is out of addresses
after some 250 VMs in a day. New VMs then get none, and no job on that network starts.

On Proxmox, OrcJo therefore gives each VMID MAC addresses of its own. A new VM has the lowest free
VMID, so it gets the lease of the one that had it before. This needs `VM.Config.Network`; without it
OrcJo says so once in its log, and each VM has a new address. Ubuntu and Arch templates must be from
OrcJo after v0.1.0: in older ones, each VM names itself to the DHCP server in a new way. Rebuild them.

On libvirt every VM has a new MAC address. With passt or libvirt's own NAT network that does no harm.
On a bridge to your network, keep the DHCP leases short.

If a machine has no address when it is ready for its job, the launch fails and says so.

### Windows templates that OrcJo builds

`base = windows-2025` installs Windows Server 2025 Standard with Desktop Experience from an ISO, on
Proxmox and libvirt. Podman can't have it. The template has the tools every job needs (Git, Node.js,
forgejo-runner) and what you name: [tool lists](#tool-lists) for compilers and other programs, and a
script of your own for the rest. The [scripts](#windows-template) build the same one, except that
nothing can sign in to OrcJo's over SSH.

```ini
[template.win2025]
base = windows-2025
providers = pve
nodes = pve1, pve3
net = bridge=vmbr0,tag=10
tools = odin                               ; optional
provision = /etc/orcjo/windows-setup.ps1   ; optional
rebuild = 30d

[pool.win2025]
provider = pve
os = windows
labels = orcjo-win2025
templates = @win2025
boot_timeout = 600
```

**What you provide.**

- The Windows ISO, under the name in `iso`. On Proxmox it is an ISO image on the provider's
  `build_storage`, on each node in `nodes`. On libvirt it is a file in the directory of the
  provider's `storage_pool`. OrcJo only reads it. The evaluation ISO from Microsoft works; another
  ISO must hold the image "Windows Server 2025 SERVERSTANDARD".
- On Proxmox, one more right for the token on the pool: `VM.Console`. The installation ISO starts
  only when a key is pressed, and OrcJo presses it through the API.
- Room: the build VM has 8 CPUs, 16 GiB of memory and a 120 GB disk, and so has every job VM.

OrcJo gets the virtio-win drivers itself, as an ISO image next to the Windows one: on Proxmox the
node downloads it; for libvirt OrcJo downloads it (840 MB, in `TMPDIR`) and uploads it. It stays
there for the next build.

**What a build does**, in the build VM:

1. Windows installs itself from an answer file, with the virtio drivers and the QEMU guest agent.
   The answer file and OrcJo's scripts are on a small ISO image that OrcJo writes. It is removed
   as soon as Windows is set up. If Windows Setup writes nothing for three minutes, OrcJo
   presses Enter: a key press meant for the ISO's prompt can reach Setup's Cancel button, and Setup
   then waits for an answer.
2. Windows Update installs everything it offers, with restarts between, until nothing is left
   (at most six rounds). `updates = off` leaves that out.
3. Git, Node.js and forgejo-runner are installed. The runner is built in the VM from its source at
   a pinned commit, with a pinned Go that is removed again.
4. The tools of your tool lists are installed.
5. Your `provision` script runs, if the definition has one.
6. The mailbox task is installed, and after a restart OrcJo checks that the runner waits for a job.
7. Windows settles, then sysprep generalizes it and powers the VM off, as in the scripts' build.

A build without updates takes about half an hour, one with updates an hour or more: the evaluation
ISO of late 2026 needed 35 minutes of updates. Each step's output is in the build's log.

**Your own script.** `provision` names a PowerShell script on the host where OrcJo runs. OrcJo
reads it when a build starts and runs it in the VM as `SYSTEM`, without a desktop, after its own
tools and your tool lists are there. It must end with status 0, within three hours; the last lines
it wrote are in the build's log. Install for the whole machine, and change the machine's `PATH`, not a
user's: jobs run as Administrator. The script is in the template only while it runs.

**Access.** OrcJo reaches the build VM through the guest agent alone. It sets up no SSH: the
OpenSSH server that Windows ships stays stopped, without a key. The Administrator password is made
anew for every build. Windows keeps it for the automatic logon, as in every job VM; OrcJo keeps it
nowhere and writes it to no log.

**Evaluation ISOs.** A job VM's evaluation period starts when it first boots (see
[below](#windows-template)), so a template does not expire with the ISO's 180 days. Rebuild for
the updates: `rebuild = 30d`, for example.

### Tool lists

A tool list says what a Windows template gets besides Git, Node.js and forgejo-runner. OrcJo has some,
which you name in `tools`:

| List | What it installs |
|---|---|
| `msvc` | Visual Studio 2022 Build Tools: the C and C++ compiler and linker, the Windows SDK, CMake, Ninja |
| `odin` | `msvc`, and the newest releases of Odin and of ols, its language server, with odinfmt |
| `rust` | `msvc`, and Rust's stable toolchain with rustup |
| `go` | Go |
| `python` | Python 3.14 |
| `dotnet` | The .NET 10 SDK |
| `java` | Java 25: the Temurin JDK |

They are in `templates/windows/tools/`. `tools = odin, python` takes two. For other programs or fixed
versions write a list of your own, put it on OrcJo's host, and name it with its whole path:
`tools = msvc, /etc/orcjo/our-tools.ini`. OrcJo reads it when a build starts, so a change to it counts
from the next build on. `orcjo --check` says what is wrong with a list, and so does a build, before it
installs Windows.

A list is an INI file with a section for each program, installed in the order they are in. Each program
comes from one of three places:

```ini
; winget: any package of https://github.com/microsoft/winget-pkgs that can be installed for all users.
[cmake]
winget = Kitware.CMake
version = 4.5.2                ; without it, the newest

; url: a file from anywhere. An .msi or .exe is run, and args says how it installs without questions.
[rust]
url = https://static.rust-lang.org/rustup/archive/1.29.4/x86_64-pc-windows-msvc/rustup-init.exe
sha256 = 0dc87b5146cae6cc2f7dd73ba0c44d5937cdbb50b3937d6a5bb3b9a8f303876b
env = RUSTUP_HOME=C:\rust\rustup, CARGO_HOME=C:\rust\cargo
args = -y --no-modify-path --default-toolchain stable
path = C:\rust\cargo\bin
check = cargo --version

; github: a file of a repository's release. With into, an archive is unpacked and not run.
[odin]
github = odin-lang/Odin
release = dev-2026-12a         ; without it, the newest
asset = odin-windows-amd64-*.zip
into = C:\odin
path = C:\odin
check = odin version
```

| Setting | Goes with | Meaning |
|---|---|---|
| `winget` | | The ID of a winget package. winget checks what it downloads against the package's manifest. |
| `version` | `winget` | The version, as `winget show --versions` has it. Without it, the newest. |
| `scope` | `winget` | `machine` (the default): only an installer for all users will do. `any`: also one that does not say whom it installs for. See below. |
| `url` | | An `https://` address. It needs `sha256` or `signer`. |
| `signer` | `url` | The organization that signed the file, such as `Microsoft Corporation`, for an address whose file changes. |
| `file` | `url` | The file's name, if the address does not end with it. |
| `github` | | `OWNER/REPOSITORY` on GitHub. |
| `release` | `github` | The release's tag. Without it, the newest that is no pre-release. |
| `asset` | `github` | The file's name, with `*` for what changes. Exactly one file of the release must fit. |
| `sha256` | `url`, `github` | The file's checksum. A GitHub release without it is checked against the one GitHub has. |
| `into` | `url`, `github` | Put the file into this directory and don't run it. An archive (zip, tar, 7z) is unpacked; if all of it is in one directory, without that directory. |
| `rename` | `into` | `OLD=NEW`, with commas between: files to rename in `into`. |
| `args` | all, not with `into` | What the installer gets on its command line. An .msi gets `/qn /norestart` anyway, and winget knows how its packages install silently. |
| `env` | all | `NAME=value`, with commas between: variables for the whole machine, set before the installation. |
| `path` | all | Directories for the machine's `PATH`, with commas between; `*` may stand for a part that changes. |
| `expect` | all | Files that must be there afterwards, with commas between; `*` as in `path`. |
| `check` | all | A command, as in `cmd.exe`, that must end with status 0 afterwards. |

A `;` or `#` after a space starts a comment. If two lists have a section of the same name, the first one
counts, so `tools = /etc/orcjo/our-tools.ini, rust` can bring an `[msvc]` of its own. A build stops at the first
program that fails, and its log says which.

The programs are installed as `SYSTEM`, but jobs run as Administrator, so a program must install for the
whole machine. What an installer puts into its user's profile, jobs don't find: give it a directory
with `env` or `args`, as for Rust above. `scope = any` is for packages whose manifest does not say whom
they are for; add an `expect` or `check` that shows where it went.

`winget` and releases without a `version` or `release` follow what is newest when the template is
built. If your jobs need one version, name it.

## Linux templates

OrcJo and the scripts build the same templates for every distro, from the distro's own cloud or
container image. Each template has forgejo-runner, the mailbox bootstrap, git, curl, jq and Node.js, which
JavaScript actions such as `actions/checkout` need. Jobs run as the user `runner`, who has no root
rights. VM templates also have rootless Podman, so a job can bring the packages it needs in an
image: with `container:` and `services:`, or with `podman` in its steps. The job containers of a
Podman provider don't have it.

| Distro | Argument, or `base` | Notes |
|---|---|---|
| Ubuntu 26.04 LTS | `ubuntu-26.04` | |
| Ubuntu 26.10 | `ubuntu-26.10` | Interim release, supported for nine months |
| Ubuntu 24.04 LTS | `ubuntu-24.04` | |
| Fedora 45 | `fedora-45` | SELinux enforcing, except for the guest agent |
| Arch | `arch` | Rolling; rebuild it often (see below) |

```sh
NET=bridge=vmbr0,tag=10 templates/linux/build-proxmox.sh root@pve1 9132 fedora-45  # per node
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
rebuild the templates now and then for security updates, or let OrcJo do it with `rebuild`. Arch's
mirrors only keep the newest packages, and installing one on an old system without upgrading the
rest can break it, so an Arch template is best rebuilt every week or two.

To add a release, add its cloud image to `templates/linux/distro.sh` and to `src/distro.odin`
and, if the pattern in `images/build.sh` does not cover it, its container image there. What one distro needs and the
others don't is in `templates/linux/cloud-config.yml`, with the reasons.

## Windows template

Windows Server 2025 Standard with Desktop Experience, built the same way for Proxmox and libvirt by the
scripts in `templates/windows/`. The build installs Windows from the evaluation ISO with an answer
file, the virtio drivers and the QEMU guest agent, then Git, Node.js, forgejo-runner, what you name and the
mailbox task. Windows logs Administrator on automatically, and the task runs the runner in that
session, so tests can open windows. Windows' own background work (Automatic Maintenance, Windows
Update, the Store) is off in the job VMs: rebuild the template for updates.

Last, the build waits for Windows to settle and generalizes it with sysprep. Every job VM then
boots into Windows' specialize and OOBE passes (`sysprep.xml.in`) and gets a SID and a computer name
of its own before the automatic logon. Its evaluation period also starts then, not when the
template was built: a new VM has a grace period of 10 days, and 180 days once it has reached
Microsoft to activate. That makes a VM take about two minutes from power-on to
its job instead of seconds; warm VMs keep it out of a job's wait. Give a Windows pool
`os = windows` and `boot_timeout = 600`.

```sh
# from the repo root; one build at a time
TOOLS=odin NET=bridge=vmbr0,tag=10 templates/windows/build-proxmox.sh all pve3 9207
TOOLS=odin templates/windows/build-libvirt.sh all root@box      # the domain orcjo-win2025
```

`TOOLS` names [tool lists](#tool-lists), and `PROVISION` a PowerShell script of your own, as `tools` and
`provision` do in a definition; both are optional. `build-proxmox.sh` expects the Windows and
virtio-win ISOs on the node already. `build-libvirt.sh` copies them to the host. Each script's header
lists its stages and settings.

OrcJo can also [build a Windows template itself](#windows-templates-that-orcjo-builds), on a schedule
and with Windows' updates.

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
template by hand, build one with a new name, change `templates` if the pool names domains (a pool
with `@definition` changes over by itself), and remove the old one once no VM uses it
(`virsh undefine --nvram`, then its disk image). OrcJo does all of that itself for the templates of
a `[template.NAME]` section. The Templates page shows a
template without OrcJo's tags only if a pool names it.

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
| `list()` | Return every machine the provider can see: id, node, status, uptime, tags, whether it is a template, and its memory (also of templates: their clones will have it). Templates are part of the list, with their tags, so that pools can name a definition. |
| `nodes()` | Optional. Return the nodes with their free memory, for placement. If this is nil, a pool uses its first template. |
| `memory_each()` | Optional. The memory of every machine, if that is a setting of the provider and not of the template. |
| `new_id(pool)` | Choose the id for the next machine. The id does not have to be reserved. |
| `create(req)` | Make a **stopped** machine from `req.template` with id `req.id` that **already carries** `req.tags`. |
| `start`, `stop`, `destroy` | Power the machine on, power it off at once, and remove a stopped machine with its disks. |
| `status(node, id)` | Read one machine's state directly. The `list` result may lag behind. |
| `set_tags(node, id, tags, description)` | Optional. Replace the tags of a running machine. Without it, the provider's pools cannot have warm machines or `keep_failed`. It must work on a stopped machine too. |
| `agent_ping(node, id)` | Say whether the agent inside the machine answers. |
| `write_file(node, id, path, content)` | Write a whole file inside the running machine. This is how the mailbox is delivered. |
| `has_address(node, id)` | Optional. Say whether a running machine has a network address beyond loopback and link-local ones. If it has none, OrcJo gives it no job. Return an error if that can't be known: the job then goes ahead. |
| `logs(node, id, os)` | Optional. Return the end of what the machine wrote about its job, some 4 KB. OrcJo asks for it before it destroys a machine that failed, in a thread of its own, and shows it on the job's page. It must come to an end, and say so in `err` if the machine does not answer. |
| `build(build)` | Optional. Build a template for `build.def` on `build.node` and return its id. See below. |
| `build_check(definition)` | Optional. Say what is wrong with a definition for this provider, when the configuration is read. |
| `remove_template(node, id)` | Optional. Remove a template with its disks. Without it, OrcJo removes no old templates there. |
| `mark_template(node, id, tags, rejected)` | Optional. Replace the tags of a template, so that `list` returns `tags` for it. They are its old ones with `orcjo-rejected` added or taken away; `rejected` says which, for a platform that can't change tags. Without it, nobody can go back to the template before. |
| `check(definitions, checks)` | Optional. For `orcjo --check`: note what is wrong with the provider's setup that `list` and `nodes` don't show, such as rights or storages. It must not change anything. |
| `check_template(template, listed, checks)` | Optional. For `orcjo --check`: say whether machines can be made from a template, and note why not. Without it, a template is good if `list` has it. |
| `forget()` | Optional. Remove the files that the provider keeps on OrcJo's own disk, such as a tunnel's. OrcJo calls it when `orcjo --check` is done. |

If machines of this type share the host's kernel, set `shared_kernel`. The config then refuses
pools that don't name the repositories they trust.

### Rules

- **Tags are the only state.** OrcJo keeps no database. Every OrcJo machine carries a tag
  string, for example `orcjo-job;p-ubuntu;h-<handle>;r-<runner>;j-<job>;rp-<repo>;t-<template>`
  (`src/model.odin`). The provider stores it with the machine and `list` returns it
  unchanged. Store it however the platform allows: PVE tags, libvirt domain metadata or
  container labels. OrcJo never asks a provider to interpret the string. A template's tags
  (`orcjo-template;...`) are set by whatever builds it; `list` returns them the same way, with
  `template` set. If the platform has no templates of its own kind, `has_template_tag` tells them.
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

### Building templates

`build` is optional: without it, a `[template.NAME]` section can't name the provider. It runs on a
thread of its own and may take as long as it needs. `src/provider_podman_build.odin` is the short
example, `src/provider_proxmox_build.odin` the one with a machine. A Windows build's steps in the
VM are the same on every provider (`src/windows_builds.odin`): the provider makes the VM with its
three CDs and gives those steps a `Win_Guest`, which runs a program in the VM and says whether the
VM is powered off.

- **Return the id only when the template is finished**: `list` then has it with `template` set
  and with `template_tags(def.name, now)`. Until then it carries only `build_tags(def.name)`. Call
  `build_trial(p, b, template)` once machines can be made from it, then set the template's tags last,
  with `build_tag`, or in a way of your own if the platform can't change tags.
- **The machine a build works on carries `build_tags(def.name)`** from the moment it exists
  until it is a template. Name it with `build_machine(b, id)` before you make it, and choose its
  id and make it between `build_lock(b)` and `build_unlock(b)`. OrcJo removes a machine with build
  tags that no build is working on: that is how a build that was cut off is cleaned up.
- **A build can be stopped.** Ask `build_stopped(b)` between steps, wait with `build_wait`, and
  return `BUILD_STOPPED`. Stopped or failed, a build removes what it made.
- **Say what you do** with `build_log` (a step, shown as the build's state) and `build_output`
  (what the platform or the machine wrote). Both end up in the build's log in the web interface,
  so keep secrets out of them.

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
