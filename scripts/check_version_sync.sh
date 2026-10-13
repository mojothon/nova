#!/usr/bin/env bash
# Fail when the version is not the same everywhere it is supposed to be.
#
# VERSION is the single source (docs/release.md).  Everything else is a
# copy, and copies drift: README's badge still said 5.0.0 and the
# Dockerfile still said 0.4.0 while VERSION was already 5.0.1.  The
# release checklist asks a human to compare them by hand, which is
# exactly the kind of check that stops being done.
set -uo pipefail
cd "$(dirname "$0")/.."

want=$(tr -d '[:space:]' < VERSION)
if [ -z "$want" ]; then
    echo "check_version_sync: VERSION is empty" >&2
    exit 1
fi

fail=0
chk() { # $1=label  $2=version read from that file
    if [ "$2" = "$want" ]; then
        printf '  ok    %-12s %s\n' "$1" "$2"
    else
        printf '  FAIL  %-12s %s (expected %s)\n' "$1" "${2:-<not found>}" "$want"
        fail=1
    fi
}

# Accept `version = "5.0.1"` and `version: 5.0.1`, with or without quotes.
_ver() { sed -n 's/.*version[":= ]*\("\?\)\([0-9][0-9.]*\).*/\2/p' "$1" | head -1; }

chk VERSION     "$want"
chk pixi.toml   "$(_ver pixi.toml)"
chk recipe.yaml "$(_ver src/recipe.yaml)"
chk README      "$(grep -oE 'badge/Version-[0-9.]+' README.md | head -1 | sed 's/.*Version-//')"
chk Dockerfile  "$(grep -oE 'image\.version="[0-9.]+"' Dockerfile | head -1 | sed 's/.*="//;s/"$//')"

if [ "$fail" -eq 0 ]; then
    echo "version in sync: $want"
else
    echo "version drifted — VERSION is the single source (docs/release.md)" >&2
fi
exit $fail
