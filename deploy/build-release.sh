#!/usr/bin/env bash
# Test OrcJo and build the binary of a release: dist/orcjo-VERSION-linux-amd64 and its checksum.
# Usage, from the root of a checkout:
#   podman run --rm -v "$PWD:/src:z" -w /src docker.io/library/debian:12 deploy/build-release.sh VERSION
# The build is made and tested on Debian 12, which has glibc 2.36. The end of the script checks that the
# binary asks for no newer one than GLIBC_MAX, so it also runs on systems that are a little older. The script
# installs packages, so run it in a container as above, as .forgejo/workflows/ci.yml does.
#
# The compiler is built from its source, because no release of Odin has core:http/server yet. It
# stays in .cache/odin, and is built again when ODIN_COMMIT changes.
set -euo pipefail
VERSION=${1:?version, such as v0.1.0}
ODIN_COMMIT=925eee2099477134f33e7674d7f05fc14be0efc0 # of 2026-12-18
GLIBC_MAX=2.34 # RHEL 9; Ubuntu 22.04 has 2.35, Debian 12 has 2.36

[[ $VERSION =~ ^[0-9A-Za-z._-]+$ ]] || { echo "not a version: $VERSION" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -qq -y --no-install-recommends ca-certificates git clang-19 llvm-19-dev libcurl4-openssl-dev libsqlite3-dev zlib1g-dev binutils >/dev/null

odin=$PWD/.cache/odin
if [ ! -x "$odin/odin" ] || [ "$(cat "$odin/commit" 2>/dev/null)" != "$ODIN_COMMIT" ]; then
	rm -rf "$odin"
	git init -q "$odin"
	git -C "$odin" fetch -q --depth 1 https://github.com/odin-lang/Odin.git "$ODIN_COMMIT"
	git -C "$odin" checkout -q FETCH_HEAD
	[ "$(git -C "$odin" rev-parse HEAD)" = "$ODIN_COMMIT" ]
	(cd "$odin" && CXX=clang++-19 LLVM_CONFIG=llvm-config-19 ./build_odin.sh release)
	rm -rf "$odin/.git" "$odin/tests" "$odin/examples"
	echo "$ODIN_COMMIT" > "$odin/commit"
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
