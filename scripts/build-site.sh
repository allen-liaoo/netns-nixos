#!/usr/bin/env bash
# Builds the site (site/default.nix) with a coverage.json for its results page,
# to ./result. Without one, it generates one from tests/catalog.json with no
# results (generate-coverage), so the page shows only statuses.
#
# Usage: nix run .#build-site [-- coverage.json]
#
# Packaged as a flake app (default.nix); it works on the working tree it's run in.
#
# `nix build .#site` builds the site without a results page.
set -euo pipefail

repo=$(git rev-parse --show-toplevel)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

if [ $# -ge 1 ]; then
  coverage=$(realpath "$1")
else
  generate-coverage "$tmp/coverage.json"
  coverage=$tmp/coverage.json
fi

# The coverage file is outside the flake, so it's passed in by path, which
# needs --impure.
nix build -L --impure --out-link "$repo/result" --expr "
  (builtins.getFlake \"git+file://$repo?shallow=1\").packages.\${builtins.currentSystem}.site.override {
    coverage = $coverage;
  }
"
