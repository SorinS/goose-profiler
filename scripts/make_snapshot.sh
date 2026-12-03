#!/bin/bash
# A goose-pprof snapshot: the tool, built by the goose given, with its
# README and design notes, in one directory and an archive of it:
#
#   dist/goose-pprof-<version>-<platform>/
#     bin/goose-pprof     the tool; the sampler's C is inside it
#     README.md, LICENSE, docs/design.md
#     VERSION
#   dist/goose-pprof-<version>-<platform>.tar.gz
#
# goose-pprof builds the programs it profiles, so where it runs it needs a
# goose and the C compiler goose uses; it does not need the goose that
# built it.
#
#   scripts/make_snapshot.sh [goose]     (default $GOOSE, else goose on PATH)
#
# The repo must be clean: VERSION names its commit. The snapshot's tool is
# then put through tests/run.py. On macOS it is signed with SIGN_ID (default
# SorinS_Signing). Windows: scripts/make_snapshot.ps1.
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
# macOS: sign every Mach-O under $1 with SIGN_ID (default SorinS_Signing,
# the self-signed identity in the login keychain). codesign is called by
# name, as find-identity -p codesigning can omit self-signed identities. A
# failure stops the snapshot, so none ships unsigned. Elsewhere, nothing.
sign_macho() {
    [ "$(uname -s)" = Darwin ] || return 0
    local id=${SIGN_ID:-SorinS_Signing} f
    while IFS= read -r f; do
        if file -b "$f" | grep -q '^Mach-O'; then
            codesign -s "$id" -f "$f"
            codesign --verify --strict "$f"
            echo "signed ${f#"$here/"} ($id)"
        fi
    done < <(find "$1" -type f)
}

goose=${1:-${GOOSE:-goose}}
goose=$(command -v "$goose")

if [ -n "$(git -C "$here" status --porcelain --untracked-files=no)" ]; then
    echo "make_snapshot: $here has uncommitted changes" >&2
    exit 1
fi
case "$(uname -s)-$(uname -m)" in
    Darwin-arm64)  platform=macos-arm64 ;;
    Darwin-x86_64) platform=macos-x86_64 ;;
    Linux-x86_64)  platform=linux-x86_64 ;;
    Linux-aarch64) platform=linux-arm64 ;;
    *)             platform=$(uname -s)-$(uname -m) ;;
esac
# This repo's tag (v0.4.0), or v0.4.0-3-g1a2b3c4 after it.
version=$(git -C "$here" describe --tags --always)
name=goose-pprof-$version-$platform
out=$here/dist/$name

rm -rf "$out" "$out.tar.gz"
mkdir -p "$out/docs"
if ! OUT="$out" "$here/scripts/build.sh" "$goose" > "$here/dist/$name.log" 2>&1; then
    tail -n 30 "$here/dist/$name.log" >&2
    echo "make_snapshot: the build failed (all of it in dist/$name.log)" >&2
    exit 1
fi
rm -f "$here/dist/$name.log"
sign_macho "$out/bin"
cp "$here/README.md" "$here/LICENSE" "$out/"
cp "$here/docs/design.md" "$out/docs/"
cat > "$out/VERSION" <<EOF
$("$out/bin/goose-pprof" version)
commit:   $(git -C "$here" rev-parse HEAD)
built by: $("$goose" version)
platform: $platform
built:    $(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

# The tests, through the snapshot's own tool.
log=$(mktemp)
trap 'rm -f "$log"' EXIT
if ! env GOOSE="$goose" GOOSE_PPROF="$out/bin/goose-pprof" python3 "$here/tests/run.py" > "$log" 2>&1 ||
   ! grep -q " 0 failed" "$log"; then
    cat "$log" >&2
    echo "make_snapshot: the tests failed" >&2
    exit 1
fi

(cd "$(dirname "$out")" && tar -czf "$name.tar.gz" "$name")
echo "$out"
cat "$out/VERSION"
echo "tests:    $(tail -n 1 "$log")"
echo "archive:  $out.tar.gz"
