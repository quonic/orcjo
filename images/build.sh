#!/usr/bin/env bash
# Build an OrcJo runner image in the orcjo user's rootless storage on a Podman host.
# Usage: images/build.sh ROOT@HOST [IMAGE_DIR]     (default ubuntu-24.04)
# The result is localhost/orcjo-runner:<IMAGE_DIR>, which is what a pool's `templates` names.
# Run deploy/provider-host.sh first. Running job containers keep the image they started with.
set -euo pipefail
HOST=${1:?root@host} NAME=${2:-ubuntu-24.04}
cd "$(dirname "$0")/$NAME"
TAG=localhost/orcjo-runner:$NAME
# Through the user's own systemd, so Podman gets that session's cgroup and D-Bus.
tar -c --owner=0 --group=0 . | ssh "$HOST" "systemd-run --machine=orcjo@.host --user --quiet --collect --pipe --wait \
  podman build --pull=newer -t $TAG -f Containerfile -"
echo "built $TAG on $HOST"
