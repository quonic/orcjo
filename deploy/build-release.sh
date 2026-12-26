#!/usr/bin/env bash
# Test OrcJo and build the binary of a release: dist/orcjo-VERSION-linux-amd64 and its checksum.
# Usage, from the root of a checkout:
#   podman run --rm -v "$PWD:/src:z" -w /src docker.io/library/debian:12 deploy/build-release.sh VERSION
# The build is made and tested on Debian 12, which has glibc 2.36. The end of the script checks that the
# binary asks for no newer one than GLIBC_MAX, so it also runs on systems that are a little older. The script
# installs packages, so run it in a container as above, as .forgejo/workflows/ci.yml does.
#
# The compiler is the release of Odin named here, checked against its SHA-256. It stays in .cache/odin,
# and is downloaded again when ODIN_SHA256 changes. A release's file names can have more in them than
# its tag (-christmas): `gh release view TAG -R odin-lang/Odin --json assets` has the names and digests.
set -euo pipefail
VERSION=${1:?version, such as v0.1.0}
ODIN_URL=https://github.com/odin-lang/Odin/releases/download/dev-2026-12a/odin-linux-amd64-dev-2026-12a-christmas.tar.gz
ODIN_SHA256=891edd28dd430925b1d22de0d73e731eb9a74d049bf16ee50244e970b94c00c3
GLIBC_MAX=2.34 # RHEL 9; Ubuntu 22.04 has 2.35, Debian 12 has 2.36

[[ $VERSION =~ ^[0-9A-Za-z._-]+$ ]] || { echo "not a version: $VERSION" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -qq -y --no-install-recommends ca-certificates curl clang-19 libcurl4-openssl-dev libsqlite3-dev zlib1g-dev binutils >/dev/null

odin=$PWD/.cache/odin
if [ ! -x "$odin/odin" ] || [ "$(cat "$odin/sha256" 2>/dev/null)" != "$ODIN_SHA256" ]; then
	rm -rf "$odin"
	mkdir -p "$odin"
	# Now and then a download from GitHub stalls: give that connection up and try again.
	curl -fsSL --http1.1 --retry 5 --retry-all-errors --speed-limit 100000 --speed-time 10 -o "$odin/odin.tar.gz" "$ODIN_URL"
	echo "$ODIN_SHA256  $odin/odin.tar.gz" | sha256sum -c --quiet
	tar -xzf "$odin/odin.tar.gz" -C "$odin" --strip-components=1 --no-same-owner
	rm "$odin/odin.tar.gz"
	echo "$ODIN_SHA256" > "$odin/sha256"
fi
export PATH=$odin:$PATH ODIN_CLANG_PATH=clang-19
odin version

rm -rf dist
mkdir -p dist
out=dist/orcjo-$VERSION-linux-amd64
odin check src -vet
odin build src -build-mode:test -define:ORCJO_VERSION="$VERSION" -out:dist/test
dist/test
rm dist/test
odin build src -o:speed -define:ORCJO_VERSION="$VERSION" -out:"$out"

[ "$("$out" --version)" = "orcjo $VERSION" ]
needs=$(objdump -T "$out" | grep -o 'GLIBC_[0-9.]*' | cut -d_ -f2 | sort -uV | tail -1)
echo "$out needs glibc $needs"
[ "$(printf '%s\n' "$needs" "$GLIBC_MAX" | sort -V | tail -1)" = "$GLIBC_MAX" ] || { echo "that is newer than $GLIBC_MAX" >&2; exit 1; }
(cd dist && sha256sum "${out#dist/}" | tee "${out#dist/}.sha256")
