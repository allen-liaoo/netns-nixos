#!/usr/bin/env bash
# Writes coverage.json (../schemas/coverage.schema.json): tests/catalog.json
# joined with each suite's latest results, indexed by option, and validates
# it. Each results file is one suite's (../lib/merge-results.sh merges a
# suite's sets), and suites may have run at different commits.
#
# Usage: tests/coverage/generate.sh <out.json> [<results.json>...]
#
# Environment:
#   SYSTEM  the system the results are for (default: x86_64-linux)
#
# Every option in a scope is listed, with the cases that set it ([] if none).
# A case no results file has (untriaged, or its suite has no results) has no
# outcome.
set -euo pipefail

if [ $# -lt 1 ]; then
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

# The results, validated, and the catalog's commits (as run-set.sh records a
# run's).
results=()
for f in "$@"; do
  tool check-jsonschema --base-uri "file://$schemas/" --schemafile "$schemas/results.schema.json" "$f" >&2
  results+=("$(realpath "$f")")
done
tool jq -n --arg rev "$(git -C "$repo" rev-parse HEAD)" \
  --arg nixpkgs "$(tool jq -r '.nodes[.nodes.root.inputs.nixpkgs].locked.rev' "$repo/flake.lock")" \
  --arg system "${SYSTEM:-x86_64-linux}" '$ARGS.positional as $results |
    { results: $results, revisions: { "netns-nixos": $rev, nixpkgs: $nixpkgs }, system: $system }' \
  --args "${results[@]}" >"$tmp/args.json"

generate() {
  nix eval --impure "$@" --expr "import $here (builtins.fromJSON (builtins.readFile $tmp/args.json))"
}
# shellcheck disable=SC2016 # Nix interpolation
generate --raw --apply 'r: builtins.concatStringsSep "" (map (w: "warning: ${w}\n") r.warnings)' >&2
generate --json --apply 'r: r.coverage' | tool jq --sort-keys . >"$tmp/coverage.json"

tool check-jsonschema --base-uri "file://$schemas/" --schemafile "$schemas/coverage.schema.json" "$tmp/coverage.json"
mv "$tmp/coverage.json" "$out"
tool jq -r --arg out "$out" '
  (.options | to_entries | map("\(.key): \(.value | length) options, \(.value | map(select(.cases != [])) | length) set by a case") | join("; ")) as $opts
  | (.suites | keys | if . == [] then "none" else join(", ") end) as $suites
  | "Wrote \($out): \($opts). Results from suites: \($suites)."' "$out" >&2
