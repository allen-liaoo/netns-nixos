#!/usr/bin/env bash
# Runs one set of a test suite (../sets.nix): builds each case, compares what
# it did with what it was expected to do, and reports. Exits non-zero if any
# case did something else.
#
# Usage: tests/lib/run-set.sh <suite> <set> [results.json]
#   e.g. tests/lib/run-set.sh upstream nat
#
# Environment:
#   SYSTEM  the system to run for (default: x86_64-linux)
#   JOBS    cases built at once (default: 2). An upstream case's evaluation
#           alone takes about 7 GB.
#   FLAKE   the flake (default: this repo as a path: flake, so files git
#           doesn't track yet count)
#
# Writes the set's results (../coverage/results.schema.json) to
# results.json (default: results-<suite>-<set>.json, / in <set> as -). On
# GitHub Actions, each case's log is a collapsible group and the step
# summary gets the set, with its cases collapsible under it.
#
# A case's outcome (results.schema.json):
#   passed / failed  the test ran. An expected failure's test is wrapped in
#     testBuildFailure (upstream/default.nix), so building the wrapper
#     means the test failed, and testBuildFailure's complaint means it passed.
#   error  it couldn't be evaluated or built. An eval check fails by not
#     evaluating, so that's `failed` for one.
# A case expected to fail may fail with `error` too: its configuration can't
# work, and some (firewall-firewalld) are rejected as early as evaluation.
set -uo pipefail

if [ $# -lt 2 ]; then
  sed -n '2,/^set -uo/p' "$0" | sed '$d; s/^# \{0,1\}//'
  exit 2
fi

repo=$(cd "$(dirname "$0")/../.." && pwd)
command -v jq >/dev/null || exec nix shell --inputs-from "$repo" nixpkgs#jq -c "$0" "$@"

suite=$1
set=$2
results=${3:-results-$suite-${set//\//-}.json}
export SYSTEM=${SYSTEM:-x86_64-linux}
export FLAKE=${FLAKE:-path:$repo}
JOBS=${JOBS:-2}
export GHA=${GITHUB_ACTIONS:-}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export tmp

if ! nix eval --json "$FLAKE#legacyPackages.$SYSTEM.testSuites.$suite.\"$set\"" >"$tmp/cases.json"; then
  echo "run-set: no set \"$set\" in suite \"$suite\" (see tests/sets.nix)" >&2
  exit 2
fi
count=$(jq length "$tmp/cases.json")
echo "$suite / $set: $count cases, $JOBS at a time"

# Builds case number $1, then prints its log and result in one piece.
run_case() {
  local i=$1 c id inst expected type log start rc outcome
  c=$(jq -c ".[$i]" "$tmp/cases.json")
  id=$(jq -r .id <<<"$c")
  inst=$(jq -r .installable <<<"$c")
  expected=$(jq -r .expected <<<"$c")
  type=$(jq -r .type <<<"$c")
  log="$tmp/$i.log"

  start=$SECONDS
  nix build -L --no-link "$FLAKE#$inst" >"$log" 2>&1
  rc=$?
  local seconds=$((SECONDS - start))

  if [ $rc -eq 0 ]; then
    if [ "$expected" = fail ]; then outcome=failed; else outcome=passed; fi
  elif grep -q "testBuildFailure: The builder did not fail" "$log"; then
    outcome=passed
  elif grep -qE "Cannot build '|builder for '" "$log"; then
    if [ "$expected" = fail ]; then outcome=error; else outcome=failed; fi
  elif [ "$type" = eval ]; then
    outcome=failed
  else
    outcome=error
  fi

  local as_expected=false icon
  case "$expected/$outcome" in
    pass/passed) as_expected=true icon="✅" ;;
    fail/failed | fail/error) as_expected=true icon="☑️" ;;
    *) icon="❌" ;;
  esac

  jq -n --argjson c "$c" --arg outcome "$outcome" --argjson seconds "$seconds" \
    --argjson ok "$as_expected" --arg icon "$icon" '
      { id: $c.id, ok: $ok, icon: $icon,
        result: ({ expected: $c.expected, outcome: $outcome, seconds: $seconds }
                 + (if $c.reasons then { reasons: $c.reasons } else {} end)) }' >"$tmp/$i.json"

  local title="$icon $id: $outcome (${seconds}s)"
  [ "$expected" = fail ] && title="$title, expected to fail"
  {
    flock 9
    if [ -n "$GHA" ]; then
      echo "::group::$title"
      cat "$log"
      echo "::endgroup::"
      [ "$as_expected" = false ] && echo "::error title=$id::expected to ${expected}, but $outcome"
    else
      echo "$title"
      [ "$as_expected" = false ] && tail -n 40 "$log" | sed 's/^/    /'
    fi
  } 9>"$tmp/lock"
  # The end of a failed case's log, for the summary.
  [ "$as_expected" = false ] && tail -n 40 "$log" >"$tmp/$i.tail"
  return 0
}
export -f run_case

seq 0 $((count - 1)) | xargs -P "$JOBS" -I{} bash -c 'run_case {}'

all=$(jq -s . "$tmp"/[0-9]*.json)
unexpected=$(jq '[.[] | select(.ok | not)] | length' <<<"$all")

nixpkgs=$(jq -r '.nodes[.nodes.root.inputs.nixpkgs].locked.rev' "$repo/flake.lock")
jq --arg rev "$(git -C "$repo" rev-parse HEAD)" --arg nixpkgs "$nixpkgs" \
  --arg system "$SYSTEM" --arg finished "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    { version: 1,
      revisions: { "netns-nixos": $rev, nixpkgs: $nixpkgs },
      system: $system, finished: $finished,
      cases: (map({ key: .id, value: .result }) | from_entries) }' <<<"$all" >"$results"

passed=$(jq '[.[] | select(.ok and .result.expected == "pass")] | length' <<<"$all")
failed=$(jq '[.[] | select(.ok and .result.expected == "fail")] | length' <<<"$all")
line="$passed passed, $failed failed as expected, $unexpected unexpected"
echo "$suite / $set: $line. Results: $results"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "<details$([ "$unexpected" -gt 0 ] && echo " open")><summary><b>$set</b>: $line</summary>"
    echo
    for f in "$tmp"/[0-9]*.json; do
      i=$(basename "$f" .json)
      jq -r '
        "<details><summary>\(.icon) <code>\(.id)</code>: \(.result.outcome) (\(.result.seconds)s)</summary>\n",
        "Expected to \(.result.expected).",
        (.result.reasons // [] | map("- " + .) | if length > 0 then "\nReasons:\n" + join("\n") else empty end)' "$f"
      if [ -f "$tmp/$i.tail" ]; then
        printf '\nEnd of the log:\n\n```\n'
        cat "$tmp/$i.tail"
        printf '```\n'
      fi
      printf '\n</details>\n\n'
    done
    echo "</details>"
  } >>"$GITHUB_STEP_SUMMARY"
fi

[ "$unexpected" -eq 0 ]
