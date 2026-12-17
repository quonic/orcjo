# Web interface

OrcJo can serve a small web interface for its administrators:

- **Overview**: what needs attention, how full each pool is, waiting jobs, and whether Forgejo and
  each provider answer.
- **Machines**: every job machine and warm machine, what it is doing and for how long.

The pages refresh themselves every five seconds. They show what OrcJo saw in its last poll, so
looking at them costs Forgejo and the providers nothing.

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

OrcJo's own server has no TLS. If `listen` is not a loopback address, passwords cross the network
in the clear, and OrcJo warns about it in its log.

## Lost password

Put an empty file called `setup` in the data directory and restart OrcJo. The setup page opens once
more, with a new code in the log. Enter the same user name to give that account a new password.

```sh
sudo touch /var/lib/orcjo/setup && sudo systemctl restart orcjo
```

## What is stored

`orcjo.db` is an SQLite database with the accounts and their sessions: passwords as Argon2id hashes,
session tokens as SHA-256 hashes. It holds nothing about jobs or machines: without it
OrcJo still finds its running jobs, and you only set up the web interface again.

Sessions end after 7 days without use, and after 30 days in any case. After 10 failed sign-ins from
one address within 15 minutes, OrcJo refuses more from it until the 15 minutes are over.

## How it is made

| File | What it does |
|---|---|
| `src/snapshot.odin` | Copies what each poll saw, for the pages to read |
| `src/web.odin` | Server, routes and request checks; the only file that uses `core:http/server` |
| `src/web_pages.odin` | The pages, as HTML |
| `src/auth.odin` | Accounts, sessions, setup |
| `src/db.odin` | SQLite |
| `src/web/` | Style sheet, script, icon, and [htmx](https://htmx.org/) 4.0.2 (Zero-Clause BSD) |

Everything in `src/web/` is built into the program. There is no JavaScript build step.

If the web interface can't start, for example because its port is taken, OrcJo logs why and goes on
running jobs without it.
