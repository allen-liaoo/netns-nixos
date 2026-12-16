#!/usr/bin/env bash
# Writes coverage.json (tests/schemas/coverage.schema.json): tests/catalog.json
# joined with each suite's latest results, indexed by option, and validates
# it. Each results file is one suite's (merge-results.sh merges a
# suite's sets), and suites may have run at different commits.
#
# Usage: nix run .#generate-coverage -- <out.json> [<results.json>...]
#
# Packaged as a flake app (default.nix); it works on the working tree it's run in.
#
# Environment:
#   SYSTEM  the system the results are for (default: x86_64-linux)
#
# Every option in a scope is listed, with the cases that set it ([] if none).
# A case no results file has (untriaged, or its suite has no results) has no
# outcome.
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "Usage: generate-coverage <out.json> [<results.json>...] (see scripts/generate-coverage.sh)" >&2
  exit 2
fi

repo=$(git rev-parse --show-toplevel)
here=$repo/tests/coverage
schemas=$repo/tests/schemas
out=$1
shift
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# The results, validated, and the catalog's commits (as run-set.sh records a
# run's).
results=()
for f in "$@"; do
  check-jsonschema --base-uri "file://$schemas/" --schemafile "$schemas/results.schema.json" "$f" >&2
  results+=("$(realpath "$f")")
done
# shellcheck disable=SC2016 # jq variables
jq -n --arg rev "$(git -C "$repo" rev-parse HEAD)" \
  --arg nixpkgs "$(jq -r '.nodes[.nodes.root.inputs.nixpkgs].locked.rev' "$repo/flake.lock")" \
  --arg system "${SYSTEM:-x86_64-linux}" '$ARGS.positional as $results |
    { results: $results, revisions: { "netns-nixos": $rev, nixpkgs: $nixpkgs }, system: $system }' \
  --args "${results[@]}" >"$tmp/args.json"

generate() {
  nix eval --impure "$@" --expr "import $here (builtins.fromJSON (builtins.readFile $tmp/args.json))"
}
# shellcheck disable=SC2016 # Nix interpolation
generate --raw --apply 'r: builtins.concatStringsSep "" (map (w: "warning: ${w}\n") r.warnings)' >&2
generate --json --apply 'r: r.coverage' | jq --sort-keys . >"$tmp/coverage.json"

check-jsonschema --base-uri "file://$schemas/" --schemafile "$schemas/coverage.schema.json" "$tmp/coverage.json"
mv "$tmp/coverage.json" "$out"
# shellcheck disable=SC2016 # jq variables
jq -r --arg out "$out" '
  (.options | to_entries | map("\(.key): \(.value | length) options, \(.value | map(select(.cases != [])) | length) set by a case") | join("; ")) as $opts
  | (.suites | keys | if . == [] then "none" else join(", ") end) as $suites
  | "Wrote \($out): \($opts). Results from suites: \($suites)."' "$out" >&2
