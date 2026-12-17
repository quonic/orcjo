#!/usr/bin/env bash
# Install or update OrcJo on a host over SSH: binary, config, secrets, systemd unit.
# Usage: deploy/install.sh USER@HOST CONFIG.ini ENV_FILE
#   CONFIG.ini goes to /etc/orcjo/orcjo.ini; ENV_FILE (FORGEJO_TOKEN=..., PROXMOX_TOKEN_ID=...,
#   PROXMOX_TOKEN_SECRET=...) to /etc/orcjo/orcjo.env, mode 0600.
# Builds build/orcjo first, with the compiler named in ODIN (default: odin). Needs passwordless
# sudo on the host, and libcurl and SQLite there (Debian, Ubuntu: libcurl4 and libsqlite3-0).
set -euo pipefail
HOST=${1:?user@host} CONF=${2:?config} ENVF=${3:?env file}
mkdir -p build
"${ODIN:-odin}" build src -o:speed -out:build/orcjo
tmp=$(ssh "$HOST" mktemp -d)
scp -q build/orcjo "$CONF" deploy/orcjo.service "$HOST:$tmp/"
scp -q "$ENVF" "$HOST:$tmp/orcjo.env"
ssh "$HOST" "set -e; cd $tmp
sudo install -m 0755 orcjo /usr/local/bin/orcjo
sudo install -d -m 0755 /etc/orcjo
sudo install -m 0644 $(basename "$CONF") /etc/orcjo/orcjo.ini
sudo install -m 0600 orcjo.env /etc/orcjo/orcjo.env
sudo install -m 0644 orcjo.service /etc/systemd/system/orcjo.service
cd / && rm -rf $tmp
sudo systemctl daemon-reload
sudo systemctl enable orcjo >/dev/null 2>&1
sudo systemctl restart orcjo
sleep 2; systemctl is-active orcjo"
