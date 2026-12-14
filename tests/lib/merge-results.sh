#!/usr/bin/env bash
# Merges results files (../schemas/results.schema.json) of one suite, from
# the same revisions and system, such as run-set.sh's per set, into one.
#
# Usage: tests/lib/merge-results.sh <out.json> <results.json>...
set -euo pipefail

if [ $# -lt 2 ]; then
  sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'
  exit 2
fi
repo=$(cd "$(dirname "$0")/../.." && pwd)
command -v jq >/dev/null || exec nix shell --inputs-from "$repo" nixpkgs#jq -c "$0" "$@"

out=$1
shift
jq -s '
  if (map([.suite, .revisions, .system]) | unique | length) > 1 then
    error("results from different suites, revisions or systems")
  else
    .[0] + { finished: (map(.finished) | max), cases: (map(.cases) | add) }
  end' "$@" >"$out"
