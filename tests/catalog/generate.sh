#!/usr/bin/env bash
# Regenerates tests/catalog.json, the test case catalog
# (catalog.schema.json), and validates it. Rerun it when the nixpkgs pin,
# tests/upstream/cases.nix, tests/upstream/adjustments.nix, the reasons cases
# don't work (the module's unsupported checks, the harness) or this repo's checks
# change; CI fails if the committed file differs, and run-set.sh if a case's
# expectation does.
#
# Usage: tests/catalog/generate.sh [jobs]    (default: nproc)
#
# The upstream cases are the tests below the pkgs.nixosTests attributes
# tests/upstream/cases.nix lists at its top level, each evaluated at the test
# level (not NixOS). A test that fails in a way nix can't catch ends the
# process, so each attribute gets its own (scan.nix `upstream`). Then each
# triaged case's reasons not to work are evaluated, also one process each
# (about 0.7 GB), and default.nix assembles the file.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
jobs=${1:-$(nproc)}
out=$(cd "$here/.." && pwd)/catalog.json
schemas=$(cd "$here/../schemas" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/upstream" "$tmp/reasons"

# Tools from the flake's own nixpkgs pin.
tool() { nix run --inputs-from "$repo" "nixpkgs#$1" -- "${@:2}"; }

nix eval --raw --impure --expr "builtins.concatStringsSep \"\n\" (import $here/scan.nix { }).upstreamTops" \
  > "$tmp/tops"
echo "Scanning the $(grep -c . "$tmp/tops") nixosTests attributes in cases.nix, $jobs at a time..." >&2

export here tmp
# shellcheck disable=SC2016
xargs -P "$jobs" -I{} sh -c '
  if ! timeout 300 nix eval --json --impure \
    --expr "(import $here/scan.nix { }).upstream \"{}\"" > "$tmp/upstream/{}.json" 2> "$tmp/upstream/{}.err"; then
    rm -f "${tmp:?}/upstream/{}.json"
    echo "{}" >> "$tmp/failed"
  fi
' < "$tmp/tops"

# Each attribute holds cases, which a failure would hide.
if [ -s "$tmp/failed" ]; then
  for top in $(sort "$tmp/failed"); do
    echo "error: couldn't scan nixosTests.$top:" >&2
    tail -n 20 "$tmp/upstream/$top.err" >&2
  done
  exit 1
fi

# Why the triaged cases are expected not to work, if they are. Evaluating
# the reasons checks each case's expectation (tests/upstream/default.nix).
system=$(nix eval --raw --impure --expr builtins.currentSystem)
export flake="path:$repo#legacyPackages.$system.upstreamTests.triaged"
nix eval --json "$flake" --apply builtins.attrNames | tool jq -r '.[]' > "$tmp/triaged"
echo "Evaluating $(wc -l < "$tmp/triaged") triaged upstream cases' reasons not to work..." >&2
# shellcheck disable=SC2016
xargs -P "$jobs" -I{} sh -c '
  nix eval --no-eval-cache --json "$flake.\"{}\".reasons" > "$tmp/reasons/{}.json" || echo "{}" >> "$tmp/unevaluated"
' < "$tmp/triaged"
if [ -s "$tmp/unevaluated" ]; then
  echo "error: couldn't evaluate these triaged cases: $(sort "$tmp/unevaluated" | tr '\n' ' ')" >&2
  exit 1
fi

assemble() {
  nix eval --impure "$@" --expr "(import $here { upstreamDir = $tmp/upstream; reasonsDir = $tmp/reasons; })"
}
# shellcheck disable=SC2016 # Nix interpolation
assemble --raw --apply 'r: builtins.concatStringsSep "\n" (map (w: "warning: ${w}") r.warnings)' >&2
echo >&2
assemble --json --apply 'r: r.tests' | tool jq --sort-keys . > "$tmp/catalog.json"

tool check-jsonschema --base-uri "file://$schemas/" --schemafile "$schemas/catalog.schema.json" "$tmp/catalog.json"
mv "$tmp/catalog.json" "$out"
echo "Wrote $out: $(grep -c '"type":' "$out") cases." >&2
