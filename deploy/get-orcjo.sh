#!/usr/bin/env bash
# Put the orcjo binary that deploy/install.sh and deploy/install-cache.sh install in build/orcjo.
#   RELEASE=v0.1.0: download that release. From a private repository: also RELEASE_TOKEN, a Forgejo
#     token that can read it (read:repository). RELEASE_REPO is the repository's address.
#   BINARY=FILE: take that file, for example one you downloaded.
#   Neither: build it, with the compiler named in ODIN (default: odin).
set -euo pipefail
mkdir -p build
if [ -n "${RELEASE:-}" ]; then
	name=orcjo-$RELEASE-linux-amd64
	dir=$(mktemp -d)
	trap 'rm -rf "$dir"' EXIT
	for file in "$name" "$name.sha256"; do
		# The token goes in through a pipe, so it is not in the list of processes.
		if [ -n "${RELEASE_TOKEN:-}" ]; then printf 'header = "Authorization: token %s"\n' "$RELEASE_TOKEN"; fi |
			curl -fsSL --retry 3 -o "$dir/$file" -K - "${RELEASE_REPO:-https://git.spyingwind.com/quonic/orcjo}/releases/download/$RELEASE/$file"
	done
	# It is from the same place as the binary: it finds a damaged download, not a forged release.
	(cd "$dir" && echo "$(cut -d' ' -f1 "$name.sha256")  $name" | sha256sum --quiet -c -)
	install -m 0755 "$dir/$name" build/orcjo
elif [ -n "${BINARY:-}" ]; then
	install -m 0755 "$BINARY" build/orcjo
else
	"${ODIN:-odin}" build src -o:speed -define:ORCJO_VERSION="$(git describe --tags --always --dirty 2>/dev/null || echo dev)" -out:build/orcjo
fi
