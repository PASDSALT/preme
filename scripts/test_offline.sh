#!/usr/bin/env bash
# Run against a temporary library so tests cannot accidentally use local cards.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p "$tmp/templates" "$tmp/scripts"
cp -R lib mix.exs mix.lock "$tmp/"
mapfile -t tests < scripts/offline-tests.txt
cp --parents test/test_helper.exs test/support/*.exs "${tests[@]}" "$tmp/"
cp scripts/import_patterns.exs "$tmp/scripts/"
cp templates/{manifest,keywords,prefixes,subject_parts,subjects}.yaml "$tmp/templates/"
ln -s "$PWD/deps" "$tmp/deps"
# Whole entries with a local text reference require the pinned input.
for name in abilities clauses; do
  awk '
    /^  - id: / { if (!skip) printf "%s", block; block = ""; skip = 0 }
    /^    local_pattern_sha256:/ { skip = 1 }
    { block = block $0 ORS }
    END { if (!skip) printf "%s", block }
  ' "templates/$name.yaml.in" > "$tmp/templates/$name.yaml"
done
cd "$tmp"
mix test "$@"
