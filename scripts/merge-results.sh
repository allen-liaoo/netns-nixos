#!/usr/bin/env bash
# Merges results files (tests/schemas/results.schema.json) of one suite, from
# the same revisions and system, such as run-set.sh's per set, into one.
#
# Usage: nix run .#merge-results -- <out.json> <results.json>...
#
# Packaged as a flake app (default.nix).
set -euo pipefail

if [ $# -lt 2 ]; then
  echo "Usage: merge-results <out.json> <results.json>..." >&2
  exit 2
fi

out=$1
shift
jq -s '
  if (map([.suite, .revisions, .system]) | unique | length) > 1 then
    error("results from different suites, revisions or systems")
  else
    .[0] + { finished: (map(.finished) | max), cases: (map(.cases) | add) }
  end' "$@" >"$out"
