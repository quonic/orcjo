#!/usr/bin/env bash
# Install or update OrcJo's cache server on a host over SSH (docs/cache.md).
# Usage: deploy/install-cache.sh USER@HOST CONFIG.ini ENV_FILE
#   CONFIG.ini, with a [cache-server] section, goes to /etc/orcjo/orcjo-cache.ini.
#   ENV_FILE (CACHE_KEY=...) goes to /etc/orcjo/orcjo-cache.env, mode 0600.
# Builds build/orcjo first, with the compiler named in ODIN (default: odin), or with RELEASE=v0.1.0
# downloads that release instead: see deploy/get-orcjo.sh. Needs passwordless
# sudo on the host, and libcurl and SQLite there (Debian, Ubuntu: libcurl4 and libsqlite3-0).
set -euo pipefail
HOST=${1:?user@host} CONF=${2:?config} ENVF=${3:?env file}
"$(dirname "$0")/get-orcjo.sh"
tmp=$(ssh "$HOST" mktemp -d)
trap 'ssh "$HOST" rm -rf "$tmp"' EXIT
scp -q build/orcjo deploy/orcjo-cache.service "$HOST:$tmp/"
scp -q "$CONF" "$HOST:$tmp/orcjo-cache.ini"
scp -q "$ENVF" "$HOST:$tmp/orcjo-cache.env"
ssh "$HOST" "set -e; cd $tmp
sudo install -m 0755 orcjo /usr/local/bin/orcjo
sudo install -d -m 0755 /etc/orcjo
sudo install -m 0600 orcjo-cache.env /etc/orcjo/orcjo-cache.env
sudo install -m 0644 orcjo-cache.ini /etc/orcjo/orcjo-cache.ini
sudo install -m 0644 orcjo-cache.service /etc/systemd/system/orcjo-cache.service
sudo systemctl daemon-reload
sudo systemctl enable orcjo-cache >/dev/null 2>&1
sudo systemctl restart orcjo-cache
sleep 2; systemctl is-active orcjo-cache"
