#!/usr/bin/env bash
# Builds the site (default.nix) with a coverage.json for its results page,
# to ./result. Without one, it generates one from tests/catalog.json with no
# results (tests/coverage/generate.sh), so the page shows only statuses.
#
# Usage: site/build.sh [coverage.json]
#
# `nix build .#site` builds the site without a results page.
set -euo pipefail

repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if [ $# -ge 1 ]; then
  coverage=$(realpath "$1")
else
  "$repo/tests/coverage/generate.sh" "$tmp/coverage.json"
  coverage=$tmp/coverage.json
fi

# The coverage file is outside the flake, so it's passed in by path, which
# needs --impure.
nix build -L --impure --out-link "$repo/result" --expr "
  (builtins.getFlake \"git+file://$repo?shallow=1\").packages.\${builtins.currentSystem}.site.override {
    coverage = $coverage;
  }
"
