#!/usr/bin/env bash
# Regenerates tests/catalog.json, the test case catalog
# (catalog.schema.json), and validates it. Rerun it when the nixpkgs pin,
# tests/upstream/files.nix, tests/upstream/adjustments.nix, which cases are
# expected to fail (the module's unsupported checks, the harness,
# tests/upstream/known-*.nix) or this repo's checks change; CI fails if the
# committed file differs, and run-set.sh if a case's expectation does.
#
# Usage: tests/catalog/generate.sh [jobs]    (default: nproc)
#
# Finding the upstream cases means evaluating every pkgs.nixosTests test at
# the test level (not NixOS), about 2300 of them. Some fail in ways nix can't
# catch, which ends the process, so each top-level attribute gets its own
# (scan.nix `upstream`). Then each triaged case's reasons to fail are
# evaluated, also one process each (about 0.7 GB), and default.nix assembles
# the file.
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
echo "Scanning $(wc -l < "$tmp/tops") top-level nixosTests attributes, $jobs at a time..." >&2

export here tmp
# shellcheck disable=SC2016
xargs -P "$jobs" -I{} sh -c '
  if ! timeout 300 nix eval --json --impure \
    --expr "(import $here/scan.nix { }).upstream \"{}\"" > "$tmp/upstream/{}.json" 2> "$tmp/upstream/{}.err"; then
    rm -f "${tmp:?}/upstream/{}.json"
    echo "{}" >> "$tmp/failed"
  fi
' < "$tmp/tops"

# Not every attribute is a set of tests (allDrivers, eval-only checks); a
# failure is only a problem if it hides a case, which a files.nix entry
# without cases or a diff in catalog.json shows.
if [ -s "$tmp/failed" ]; then
  echo "warning: couldn't list these nixosTests attributes: $(sort "$tmp/failed" | tr '\n' ' ')" >&2
fi

# Which triaged cases are expected to fail, and why.
system=$(nix eval --raw --impure --expr builtins.currentSystem)
export flake="path:$repo#legacyPackages.$system.upstreamTests.triaged"
nix eval --json "$flake" --apply builtins.attrNames | tool jq -r '.[]' > "$tmp/triaged"
echo "Evaluating $(wc -l < "$tmp/triaged") triaged upstream cases' reasons to fail..." >&2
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
