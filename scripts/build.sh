#!/bin/sh
# Builds goose-pprof into build/bin/.
#
#   scripts/build.sh [compiler]
#
# The compiler is the first argument, else $GOOSE, else goose on PATH.
# goose-sys is fetched on the first build. The sampler (sampler/gsprof.c) is
# embedded in the binary, so build/bin/goose-pprof runs on its own.
set -eu

REPO=$(cd "$(dirname "$0")/.." && pwd)
GOOSE=${1:-${GOOSE:-goose}}
OUT=${OUT:-$REPO/build}

case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*) EXE=.exe ;;
    *) EXE= ;;
esac

mkdir -p "$OUT/bin"
"$GOOSE" build -o "$OUT/bin/goose-pprof$EXE" "$REPO/src/main.goose"
echo "built $OUT/bin/goose-pprof$EXE"
