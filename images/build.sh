#!/usr/bin/env bash
# Build an OrcJo runner image in the orcjo user's rootless storage on a Podman host.
# Usage: images/build.sh ROOT@HOST DISTRO     (ubuntu-26.04, fedora-45, arch, ...)
# The result is localhost/orcjo-runner:DISTRO, which is what a pool's `templates` names. It is also
# labelled as built for DEFINITION (from the environment; default: DISTRO without dots), so a pool
# can say `templates = @DEFINITION` instead.
# Run deploy/provider-host.sh first. Running job containers keep the image they started with.
set -euo pipefail
HOST=${1:?root@host} DISTRO=${2:?distro}
case $DISTRO in
ubuntu-[0-9][0-9].[0-9][0-9]) BASE=docker.io/library/ubuntu:${DISTRO#*-} ;;
fedora-[0-9][0-9]) BASE=registry.fedoraproject.org/fedora:${DISTRO#*-} ;;
arch) BASE=docker.io/library/archlinux:latest ;;
*) echo "unknown distro: $DISTRO" >&2; exit 1 ;;
esac
cd "$(dirname "$0")"
TAG=localhost/orcjo-runner:$DISTRO
DEFINITION=${DEFINITION:-${DISTRO//./}}
[[ $DEFINITION =~ ^[a-z0-9-]+$ ]] || { echo "bad definition: $DEFINITION (a-z, 0-9 and -)" >&2; exit 1; }
# Through the user's own systemd, so Podman gets that session's cgroup and D-Bus.
# --no-cache: the packages come from a RUN line that never changes, so a rebuild for security
# updates would otherwise reuse the old ones.
tar -c --owner=0 --group=0 Containerfile orcjo-bootstrap | ssh "$HOST" "systemd-run --machine=orcjo@.host --user --quiet --collect --pipe --wait \
  podman build --pull=newer --no-cache --build-arg BASE=$BASE --label 'orcjo.tags=orcjo-template;d-$DEFINITION;b-$(date +%s)' -t $TAG -f Containerfile -"
echo "built $TAG on $HOST"
