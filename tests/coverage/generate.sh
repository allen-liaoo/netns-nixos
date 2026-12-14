#!/usr/bin/env bash
# Writes coverage.json (../schemas/coverage.schema.json): tests/catalog.json
# joined with a run's results, indexed by option, and validates it. Several
# results files (one per suite, from the same revisions) are merged first
# (../lib/merge-results.sh).
#
# Usage: tests/coverage/generate.sh <out.json> <results.json>...
#
# Every option in a scope is listed, with the cases that set it ([] if none).
# A case missing from the results (untriaged, or its suite didn't run) has
# no outcome.
set -euo pipefail

if [ $# -lt 2 ]; then
  sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'
  exit 2
fi

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
schemas=$repo/tests/schemas
out=$1
shift
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Tools from the flake's own nixpkgs pin.
tool() { nix run --inputs-from "$repo" "nixpkgs#$1" -- "${@:2}"; }

"$repo/tests/lib/merge-results.sh" "$tmp/results.json" "$@"

generate() {
  nix eval --impure "$@" --expr "import $here { results = $tmp/results.json; }"
}
# shellcheck disable=SC2016 # Nix interpolation
generate --raw --apply 'r: builtins.concatStringsSep "" (map (w: "warning: ${w}\n") r.warnings)' >&2
generate --json --apply 'r: r.coverage' | tool jq --sort-keys . >"$tmp/coverage.json"

tool check-jsonschema --base-uri "file://$schemas/" --schemafile "$schemas/coverage.schema.json" "$tmp/coverage.json"
mv "$tmp/coverage.json" "$out"
tool jq -r --arg out "$out" '
  .options | to_entries | map("\(.key): \(.value | length) options, \(.value | map(select(.cases != [])) | length) set by a case")
  | "Wrote \($out): " + join("; ") + "."' "$out" >&2
