# Job cache

`actions/cache`, and actions that use it such as `actions/setup-node`, keep files between jobs. An
OrcJo job machine lives for one job, so it needs a place elsewhere. That is the cache server: OrcJo's
own program, started with `--cache-server` on a machine with disk space. Workflows need no change.

If the cache server does not answer, jobs run without it.

## Setting it up

1. Make a key, which only OrcJo and the cache server may have:

   ```sh
   openssl rand -hex 32
   ```

2. Install the cache server on a machine that the job machines can reach. It needs libcurl and
   SQLite, like OrcJo. On Proxmox, `deploy/create-vm.sh` makes a VM for it. Write `orcjo-cache.ini`:

   ```ini
   [cache-server]
   listen = 0.0.0.0:8090
   key_env = CACHE_KEY
   max_size = 150
   ```

   Put `CACHE_KEY=...` in a file of its own, then:

   ```sh
   deploy/install-cache.sh USER@HOST orcjo-cache.ini cache.env
   ```

3. Put the same `CACHE_KEY=...` in OrcJo's environment file, restart OrcJo, and add to its
   configuration:

   ```ini
   [cache]
   url = http://cache.example.com:8090
   key_env = CACHE_KEY
   ```

4. Build the templates and images anew. Those from before OrcJo had a cache don't pass the address on,
   and their jobs run without it.

| `[cache]` | Meaning |
|---|---|
| `url` | The cache server's address, as the job machines reach it |
| `key_env`, `key_file` | The environment variable or file with the key |

| `[cache-server]` | Default | Meaning |
|---|---|---|
| `listen` | | `ADDRESS:PORT` |
| `key_env`, `key_file` | | The same key as OrcJo's |
| `max_size` | | The most it keeps, in GB. The disk needs `repo_size` on top of it, for uploads that are not finished |
| `repo_size` | a quarter of `max_size` | The most one repository may keep, in GB. It is also the limit for one entry, and for all unfinished uploads together |
| `unused_days` | `14` | An entry that no job has used for so long is removed |
| `data_dir` | | Where it keeps them. The systemd unit sets it to `/var/lib/orcjo-cache` |

When there is no room, entries of pull requests go first, then those not used for the longest time.
What a pull request saves never pushes out what branches saved: if they use all the room, it is not
saved. Unfinished uploads of pull requests get at most half of `repo_size`.

## Who can read and write what

OrcJo gives each job an address of its own. It has the repository and the pull request in it, signed
with the key. So a job can't choose them, and the key never reaches a job machine.

| Job of | Reads | Writes |
|---|---|---|
| A branch, a tag, a schedule or a manual run | The repository's entries | The repository's entries |
| A pull request, from a fork or not | Its own entries, then the repository's | Only its own entries |

- A pull request can't change what the repository's branches build with. After the merge, a branch
  saves its own entry.
- A job of a pull request can read everything the repository's branches saved. Don't cache secrets.
- If Forgejo does not say what started a run, its jobs get no cache.
- The address works until the machine's `max_lifetime` is over, also if the job ends sooner. Whoever
  learns it can do what that job could, nothing more.
- The traffic is not encrypted. Keep it in a network you trust, or put a reverse proxy with TLS in
  front, which sets `X-Forwarded-Proto: https`, and use its address as `url`.

## Looking into it

`journalctl -u orcjo-cache` on the cache server has a line for each entry that was found, not found or
saved. OrcJo's own log says when a job starts without the cache, and why.

To empty the cache, stop the service, delete what is in its data directory, and start it again.
