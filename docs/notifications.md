# Notifications

OrcJo can send a message through a webhook when something needs attention, and another when it is
over. It works with and without the web interface.

| Message | When |
|---|---|
| Forgejo does not answer | OrcJo cannot read the waiting jobs, so no job starts |
| Provider NAME does not answer | Its pools take no jobs |
| Pool NAME has no template | There is nothing to make its machines from |
| Launches in pool NAME keep failing | Three or more launches or warm machines failed and none has worked since. Not while the pool is paused |
| The build of template NAME failed | At once; OrcJo goes on trying, and says so again only after a build has worked |
| Jobs wait for more than 1 h | A pool could run them, but none has room for them, or it is paused |
| Jobs that no pool can run wait for more than 1 h | Perhaps a label is misspelled |

There is one message for a problem, however long it lasts, not one for each poll.

## Setting it up

```ini
[notify]
url_env = NOTIFY_URL
format = ntfy
```

The address is a secret, because whoever has it can send messages there. So it is not in the
configuration: put it in OrcJo's environment file, or in a file that `url_file` names.

```sh
echo 'NOTIFY_URL=https://ntfy.example.com/orcjo-k3J9xQ' | sudo tee -a /etc/orcjo/orcjo.env
sudo systemctl restart orcjo
```

To add the section in the web interface, put the address in the environment file and restart first:
OrcJo does not save a configuration that names a variable it does not have.

Then send a test message, with the same configuration and secrets:

```sh
sudo orcjo -c /var/lib/orcjo/orcjo.ini --env-file /etc/orcjo/orcjo.env --test-notify
```

| Setting | Default | Meaning |
|---|---|---|
| `url_env`, `url_file` | | The environment variable or file with the address |
| `format` | `json` | What the receiver understands, see below |
| `token_env`, `token_file` | | A token, sent as `Authorization: Bearer ...`, if the receiver wants one |
| `delay` | `120` | Seconds a problem must be there before a message says so, and be gone before one says that it is over. A problem that comes and goes is one problem, and only the time it is there counts |
| `job_waits` | `3600` | Seconds a job may wait for a machine before a message says so. `0`: any time |

| `format` | For | What is sent |
|---|---|---|
| `ntfy` | [ntfy](https://ntfy.sh/). The address has the topic | The text, with the title, a priority and, if `[web] url` is set, a link to the web interface |
| `slack` | Slack, Mattermost, Rocket.Chat, and Matrix through [hookshot](https://matrix-org.github.io/matrix-hookshot/) | `{"text": "..."}` |
| `discord` | Discord | `{"content": "..."}` |
| `json` | Your own program | `{"event": "problem", "key": "provider/pve", "title": "...", "text": "...", "url": "...", "time": 1766221200}`. `event` is `over` at the end, with the same `key` |

## What is in a message

The messages go to a server that may not be yours. So they have only OrcJo's own words and names
from the configuration: pools, providers, their nodes and template definitions, and the address of
the web interface. They never have error texts, or the names of jobs and repositories. Look those up
in the web interface or the log.

## Limits

- If the receiver does not answer, OrcJo tries four times in all, within nearly four minutes. Then
  it gives the message up and writes that to its log. A message that goes out more than five minutes
  late says so.
- OrcJo forgets what it has told when it restarts. A problem that is still there is told again after
  `delay`. If it ended in the meantime, no message says so.
- If OrcJo itself is down, it can't tell you. For that, watch `/metrics` from another machine: see
  [web.md](web.md#monitoring).
