#!/bin/bash
# Publish all built conda packages under output/ to the Prefix `mojo-force`
# channel. Requires:
#   - PREFIX_API_KEY exported (token from https://prefix.dev)
#   - built artifacts present (run `make build` first)
#
# Fails loudly on missing key / missing artifacts instead of silently
# swallowing upload errors (the old `|| true` hid failures and made CI
# report success while the channel was never updated).

set -euo pipefail

cd "$(dirname "$0")/.."

if [ -z "${PREFIX_API_KEY:-}" ]; then
    echo "ERROR: PREFIX_API_KEY is not set. Refusing to publish." >&2
    echo "  Obtain a token from https://prefix.dev, then:" >&2
    echo "    export PREFIX_API_KEY=<token>" >&2
    exit 1
fi

FOUND=0
for file in output/**/*.conda; do
    [ -f "$file" ] || continue
    FOUND=1
    echo "Uploading $file ..."
    pixi run rattler-build upload prefix -c "mojo-force" "$file"
done

if [ "$FOUND" -eq 0 ]; then
    echo "ERROR: no .conda artifacts found under output/ — run 'make build' first." >&2
    exit 1
fi

echo "Publish complete."
