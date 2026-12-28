#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
bin="./bin/asset-cache"
if [[ -f ./bin/asset-cache.exe ]]; then
  bin="./bin/asset-cache.exe"
fi
"$bin" version | grep -q "asset-cache 0.1.0"
"$bin" help all | grep -q "authority"
"$bin" help all | grep -q "put blob"
store="$(mktemp -d)"
export ASSET_CACHE_STORE="$store"
"$bin" put blob examples/grammars/asciidoc/1.2/url | grep -q "sha256:"
"$bin" put record devcentr.org grammars asciidoc 1.2 url \
  --file examples/grammars/asciidoc/1.2/url \
  --authority https://devcentr.org/.well-known/asset-cache/v1/records/grammars/asciidoc/1.2/url \
  --media-type text/plain
"$bin" show devcentr.org grammars asciidoc 1.2 url | grep -q "authority: https://devcentr.org/"
