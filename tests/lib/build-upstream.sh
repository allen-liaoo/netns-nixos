#!/usr/bin/env bash
# Builds every upstream case expected to pass, one `nix build` per case.
# Each case's evaluation needs about 7 GB; evaluating them all in one process
# (the upstream-scripted check) needs more memory than a CI runner has. Keeps
# going after a failure, and exits non-zero if any case failed. Not a test
# itself.
#
# Usage: tests/lib/build-upstream.sh [system]    (default: x86_64-linux)
#
# On GitHub Actions, each case's log is a collapsible group, a failed case
# gets an error annotation, and the step summary gets a table of results.
set -uo pipefail

system=${1:-x86_64-linux}
suite=".#legacyPackages.$system.upstreamTests.scripted"
gha=${GITHUB_ACTIONS:-}
log=$(mktemp)
trap 'rm -f "$log"' EXIT

cases=$(nix eval --raw "$suite.passing" --apply 'p: builtins.concatStringsSep " " (builtins.attrNames p)') || exit 1
failed=()
summary='| Case | Result | Time |\n|---|---|---|\n'

for c in $cases; do
  [ -n "$gha" ] && echo "::group::$c"
  start=$SECONDS
  if nix build -L --no-link "$suite.cases.$c" 2>&1 | tee "$log"; then
    result=passed
  else
    result=failed
    failed+=("$c")
  fi
  [ -n "$gha" ] && echo "::endgroup::"
  time=$((SECONDS - start))

  echo "$c: $result (${time}s)"
  if [ "$result" = failed ]; then
    # The end of the log has nix's error and the test driver's failure.
    tail -n 40 "$log" | sed 's/^/  /'
    [ -n "$gha" ] && echo "::error title=Upstream case $c failed::Reproduce with: nix build -L $suite.cases.$c"
  fi
  summary+="| \`$c\` | $result | ${time}s |\n"
done

[ -n "${GITHUB_STEP_SUMMARY:-}" ] && printf '%b' "$summary" >> "$GITHUB_STEP_SUMMARY"

if [ "${#failed[@]}" -gt 0 ]; then
  echo "${#failed[@]} of $(wc -w <<< "$cases") cases failed: ${failed[*]}"
  exit 1
fi
echo "All $(wc -w <<< "$cases") cases passed."
