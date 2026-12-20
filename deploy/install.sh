#!/usr/bin/env bash
# Install or update OrcJo on a host over SSH: binary, config, secrets, systemd unit, and a rule
# for needrestart, if the host has it, not to restart OrcJo by itself (deploy/needrestart.conf).
# Usage: deploy/install.sh USER@HOST CONFIG.ini ENV_FILE
#   CONFIG.ini goes to /var/lib/orcjo/orcjo.ini, but only if the host has none: from then on the
#   host's file is the one in use, and the web interface may have changed it. To replace it, set
#   REPLACE_CONFIG=1; the host's file is then kept as orcjo.ini.old.
#   ENV_FILE (FORGEJO_TOKEN=..., PROXMOX_TOKEN_ID=..., PROXMOX_TOKEN_SECRET=...) goes to
#   /etc/orcjo/orcjo.env, mode 0600.
# Builds build/orcjo first, with the compiler named in ODIN (default: odin), or with RELEASE=v0.1.0
# downloads that release instead: see deploy/get-orcjo.sh. Needs passwordless
# sudo on the host, and libcurl and SQLite there (Debian, Ubuntu: libcurl4 and libsqlite3-0).
set -euo pipefail
HOST=${1:?user@host} CONF=${2:?config} ENVF=${3:?env file}
"$(dirname "$0")/get-orcjo.sh"
tmp=$(ssh "$HOST" mktemp -d)
scp -q build/orcjo deploy/orcjo.service deploy/needrestart.conf "$HOST:$tmp/"
scp -q "$CONF" "$HOST:$tmp/orcjo.ini"
scp -q "$ENVF" "$HOST:$tmp/orcjo.env"
ssh "$HOST" "set -e; cd $tmp
sudo install -m 0755 orcjo /usr/local/bin/orcjo
sudo install -d -m 0755 /etc/orcjo
sudo install -m 0600 orcjo.env /etc/orcjo/orcjo.env
sudo install -m 0644 orcjo.service /etc/systemd/system/orcjo.service
# Debian, Ubuntu: needrestart restarts services after a library upgrade, and that ends a build.
if [ -d /etc/needrestart/conf.d ]; then sudo install -m 0644 needrestart.conf /etc/needrestart/conf.d/orcjo.conf; fi
# On a new host systemd takes this directory over, with what is in it, at the first start.
state=/var/lib/orcjo
sudo test -d \$state || sudo install -d -m 0700 \$state
if sudo test -e \$state/orcjo.ini && [ -z '${REPLACE_CONFIG:-}' ]; then
	sudo cmp -s orcjo.ini \$state/orcjo.ini || echo 'kept the configuration on the host, which differs from yours (REPLACE_CONFIG=1 replaces it)'
else
	if sudo test -e \$state/orcjo.ini; then sudo cp -p \$state/orcjo.ini \$state/orcjo.ini.old; fi
	sudo install -m 0644 orcjo.ini \$state/orcjo.ini
	sudo chown --reference=\$state/ \$state/orcjo.ini
fi
cd / && rm -rf $tmp
sudo systemctl daemon-reload
sudo systemctl enable orcjo >/dev/null 2>&1
sudo systemctl restart orcjo
sleep 2; systemctl is-active orcjo"
