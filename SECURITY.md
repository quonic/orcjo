# Security

This page says how to report a security bug in OrcJo, which reports the project accepts as
security bugs, and which parts of a setup are yours to keep safe.

## Reporting a security bug

Do not open a public issue or pull request for a security bug.

Send an email to <security@spyingwind.com>. It goes to the owner of the repository.

Please include:

- the version of OrcJo you run (`orcjo --version`);
- the provider type (Proxmox, libvirt or Podman) and anything else about your setup that matters;
- the steps that show the bug, and what someone could do with it;
- the lines of `orcjo.ini` and of the log that matter. Take tokens, keys, passwords and the setup
  code out first.

OrcJo has one maintainer and no bug bounty. You get an answer as soon as the maintainer has read
your report. Please keep the bug to yourself until a fix is out. If you want it, the fix names you.

Fixes go to the `main` branch and into the next release. Older releases get none.

A bug that is not about security goes in the issue tracker as usual. If you are not sure which
kind it is, report it by email.

## What OrcJo is trusted with

To judge a report it helps to know what is at stake:

- OrcJo holds a Forgejo token that can create runners (`write:admin` for global runners), a token
  or SSH key for each provider that can make and destroy machines there, and the accounts of its
  web interface.
- OrcJo runs workflows in machines it makes. Workflow code is not trusted: it comes from anyone
  who may run a workflow in a repository that a pool serves.
- An account of the web interface is an administrator's or a viewer's. An administrator can change
  the whole configuration, which decides where OrcJo sends its tokens and what its machines are made
  from. A viewer can change nothing, but sees the names of all repositories and jobs OrcJo runs,
  private ones too, the logs of builds and of machines that failed, the names of pools, providers
  and nodes, and the providers' error messages.
- Whoever is root on OrcJo's host, or can read its environment file, its data directory or its
  log, has everything OrcJo has.

## Who is responsible for what

The rule: **OrcJo is responsible for what its own code, scripts and documentation do. You are
responsible for where you run it, what you connect it to, and what you add to it.**

If you set OrcJo up as the documentation says and the result is not safe, that is a bug in OrcJo,
also when the mistake is in the documentation. If the setup differs from the documentation in a
way the documentation warns about, it is yours.

| You, who run OrcJo | The OrcJo project |
|---|---|
| Who can reach the web interface. It is made for a private network, behind a reverse proxy with TLS on the same host. **Do not open it to the Internet.** | The web interface itself: sign-in, setup, sessions, the checks on each request, and what each page shows |
| Who gets an account, and whether it is an administrator's. With `forgejo_admins` and `forgejo_viewers`: who has those names and is in those teams in Forgejo | That nobody without an account, no viewer, and no other web site in an administrator's browser, can do what an administrator can |
| Forgejo, forgejo-runner, Proxmox VE, libvirt, QEMU, Podman, the reverse proxy and the operating systems: their settings and their updates | How OrcJo uses them: the requests it makes, the commands it runs, and what it does with their answers |
| The tokens and keys: the rights you give them, the files they are in, and who can read those | That OrcJo keeps them out of its log, its pages, its database, build logs and job machines |
| Which repositories a pool serves, and who may run workflows in them (in Forgejo: also which pull requests from forks are approved to run) | That a job only goes to a pool whose `labels`, `repos` and `scope` allow it |
| The network of the job machines: what a job can reach from there | That a job machine gets one single-use runner token for its own job and nothing else of OrcJo's, and that it is destroyed after the job |
| What you add to a template: a `provision` script, tool lists and the programs they name, templates and images you built your own way. And how often templates are rebuilt for updates | The scripts and files in this repository, and the templates and hosts they make when used as documented |
| Everything else on the provider: your own VMs and containers | That OrcJo only changes or destroys machines that carry its tags |

## In scope

A report is in scope if the bug is in something that comes with OrcJo: the program (`src/`), or a
script or file in `deploy/`, `templates/`, `images/` or `spikes/`, or the documentation.

Examples:

- **Web interface.** Getting in without an account or without the setup code. A viewer changing
  something, or seeing the configuration. Taking over a
  session. Getting past the limit on failed sign-ins. Making an administrator's browser do
  something from another web site (CSRF). Text from Forgejo, such as the name of a job, a
  repository or a branch, or from a job machine that runs as script in a page (XSS). Reading `/metrics` without a token
  or a session. A change that should ask for the password and does not.
- **Input that OrcJo does not control.** Anything from a workflow, a repository, a job machine or
  an answer of Forgejo or a provider that makes OrcJo run a command, write a file, change its
  configuration or its database, or stop working.
- **Secrets.** A token, key or password that shows up in the log, on a page, in a build log, in
  the database, in an error message or inside a job machine, other than the runner token of that
  machine's own job.
- **Jobs.** A job that gets another job's runner token or data. A job that reaches OrcJo's own
  tokens. A job machine that outlives what `max_lifetime` allows because of what the job did. A
  job that runs in a pool that should not have taken it, for example a Podman pool whose `repos`
  does not name its repository.
- **Machines.** OrcJo changing or destroying a machine or template that does not carry its tags.
- **Scripts and files that come with OrcJo.** A host prepared with `deploy/provider-host.sh` that
  is more open than the documentation says: the SSH key gives a shell, or a libvirt VM reaches
  services on the host's loopback. A template or image built by the scripts or by OrcJo that has
  a known password, a way to sign in that the documentation and the script do not name, or
  something downloaded without a check of its checksum. `deploy/orcjo.service` or
  `deploy/install.sh` giving OrcJo or anyone else more rights than they need, when that can be
  used for something.
- **Configuration.** The configuration pages writing a file other than `orcjo.ini` and its
  backup, or saving a configuration that OrcJo's own checks refuse, such as a Podman pool without
  `repos`.
- **Documentation.** A setup made exactly as the documentation says that is not safe.

## Out of scope

- **Other projects' bugs.** Forgejo, forgejo-runner, Proxmox VE, QEMU, libvirt, Podman, passt,
  Linux, Windows, the Odin compiler and its libraries, libcurl, SQLite and htmx. Report those to
  their own projects. That includes a job that breaks out of its VM or container through a bug in
  the hypervisor, the container runtime or the kernel. It becomes OrcJo's bug when OrcJo uses one
  of them in an unsafe way, or when a script of OrcJo's pins a version with a known bug while a
  fixed one exists.
- **A web interface that is open to the Internet, or reached without TLS.** The documentation
  says to do neither. Out of scope are reports that come down to this: the page can be found or
  reached from the Internet, a password read from a connection without TLS, a `listen` address
  that is not a loopback address, or what a flood of requests does. A bug in sign-in or sessions
  stays in scope however the attacker reached the page.
- **What an administrator can do.** An administrator can change the configuration, point OrcJo at
  another Forgejo or provider, name a tool list or a `provision` script, and remove machines and
  templates. None of that is a way to gain rights: the account has them.
- **What someone with access to OrcJo's host can do.** Root, or anyone who can read
  `/etc/orcjo/`, the data directory or the log. The setup code is in the log on purpose.
- **What a job does inside its own machine.** The wall around a job is its machine, not the user
  it runs as (`runner` on Linux, Administrator on Windows). A job can read its own runner token,
  become root in its machine if the system lets it, use all the machine's CPU, memory and disk,
  and reach whatever the machine's network reaches. What it can reach on your network is a
  question of your network.
- **Podman pools and jobs you do not trust.** Containers share the host's kernel. That is why a
  Podman pool must name the repositories it trusts. Running jobs you do not trust there is a
  choice of yours.
- **Setups the documentation warns about.** For example libvirt with `mode = system`, a token
  with more rights than the documentation asks for, a provider host set up in another way than
  with `deploy/provider-host.sh`, or two OrcJos on one provider socket.
- **What you add.** Your own `provision` script and tool lists, the programs that any tool list
  installs (they come from their makers, from winget and from GitHub), templates, images and reverse proxy, and the
  secrets your workflows get from Forgejo.
- **Tokens and keys that got out another way.** A leaked environment file, a key in a backup, a
  token pasted into an issue.
- **Reports with nothing to show.** The output of a scanner, a header or setting that could be
  stricter, or a library that could be newer, without a way to use it against OrcJo. These are
  welcome in the issue tracker as ordinary issues.
