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
#   RETRIES times a VM or upstream case is built again if it doesn't do what
#           was expected (default: 1), so a flaky test doesn't fail the run.
#           The result counts the attempts and keeps the last one's outcome.
#           An eval case isn't retried: evaluation is deterministic.
#   FLAKE   the flake (default: this repo as a path: flake, so files git
#           doesn't track yet count)
#
# Writes the set's results (../schemas/results.schema.json) to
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
#
# What a case is expected to do is evaluated (../sets.nix), and the results
# don't repeat it: the coverage data takes it from catalog.json. So a case
# whose expectation catalog.json records differently fails too, whatever it
# did, until catalog.json is regenerated (catalog/generate.sh).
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
export RETRIES=${RETRIES:-1}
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

# A case's steps file as a list: ✓ or ✗, then the step's name.
step_list() { awk -F'\t' '{ print "  " ($1 == "passed" ? "✓" : "✗") " " $2 }' "$1"; }
export -f step_list

# The outcome of building a case, from the build's exit code and log.
outcome_of() {
  local rc=$1 log=$2 expected=$3 type=$4
  if [ "$rc" -eq 0 ]; then
    if [ "$expected" = fail ]; then echo failed; else echo passed; fi
  elif grep -q "testBuildFailure: The builder did not fail" "$log"; then
    echo passed
  elif grep -qE "Cannot build '|builder for '" "$log"; then
    if [ "$expected" = fail ]; then echo error; else echo failed; fi
  elif [ "$type" = eval ]; then
    echo failed
  else
    echo error
  fi
}
export -f outcome_of

# Builds case number $1 (again, up to RETRIES times, while it doesn't do
# what was expected), then prints its log and result in one piece.
run_case() {
  local i=$1 c id inst expected type rc outcome ok attempts=0 start
  c=$(jq -c ".[$i]" "$tmp/cases.json")
  id=$(jq -r .id <<<"$c")
  inst=$(jq -r .installable <<<"$c")
  expected=$(jq -r .expected <<<"$c")
  type=$(jq -r .type <<<"$c")
  local log="$tmp/$i.log"     # the last attempt's
  local all="$tmp/$i.all.log" # every attempt's
  local tries="$tmp/$i.tries" # every attempt's outcome and seconds

  : >"$all"
  : >"$tries"
  while :; do
    attempts=$((attempts + 1))
    start=$SECONDS
    nix build -L --no-link "$FLAKE#$inst" >"$log" 2>&1
    rc=$?
    outcome=$(outcome_of $rc "$log" "$expected" "$type")
    printf "%s\t%s\n" "$outcome" $((SECONDS - start)) >>"$tries"
    case "$expected/$outcome" in
      pass/passed | fail/failed | fail/error) ok=true ;;
      *) ok=false ;;
    esac
    if [ $attempts -gt 1 ] || [ $ok = false ]; then
      echo "──── attempt $attempts: $outcome" >>"$all"
    fi
    cat "$log" >>"$all"
    if [ $ok = true ] || [ "$type" = eval ] || [ $attempts -gt "$RETRIES" ]; then
      break
    fi
  done
  local seconds
  seconds=$(awk -F"\t" "{ s += \$2 } END { print s }" "$tries")

  # The case's steps, one "passed|failed<TAB>name" per line: an eval check's
  # tests (lib/eval.nix), or a VM test's subtests, from the driver's log
  # ("[1.2s] subtest: <name>", then "[3.4s] (finished: subtest: <name>, in
  # 2.2 seconds)" unless it failed). A cached build prints no log, so that
  # comes from the store.
  local steps="$tmp/$i.steps"
  if [ "$type" = eval ]; then
    nix eval --json "$FLAKE#$inst.steps" 2>/dev/null \
      | jq -r '.[] | "\(if .passed then "passed" else "failed" end)\t\(.name)"' >"$steps"
  else
    local src=$log
    if ! grep -q '] subtest: ' "$log" && [ $rc -eq 0 ]; then
      nix log "$FLAKE#$inst" >"$tmp/$i.stored" 2>/dev/null
      src="$tmp/$i.stored"
    fi
    awk '
      { gsub(/\033\[[0-9;]*m/, "") }
      /\] \(finished: subtest: / {
        s = $0; sub(/.*\] \(finished: subtest: /, "", s); sub(/, in [0-9.]+ seconds\)$/, "", s)
        done[s] = 1; next
      }
      /\] subtest: / { s = $0; sub(/.*\] subtest: /, "", s); order[++n] = s }
      END { for (i = 1; i <= n; i++) print (done[order[i]] ? "passed" : "failed") "\t" order[i] }
    ' "$src" >"$steps" 2>/dev/null
  fi
  # A case whose expectation catalog.json records differently (../sets.nix)
  # fails too, whatever it did: the coverage data would be wrong.
  local stale
  stale=$(jq -r .stale <<<"$c")
  local icon
  if [ $ok = false ] || [ "$stale" = true ]; then
    icon="❌"
  elif [ "$expected" = fail ]; then
    icon="☑️"
  else
    icon="✅"
  fi

  jq -n --argjson c "$c" --arg outcome "$outcome" --rawfile tries "$tries" \
    --argjson ok "$([ $ok = true ] && [ "$stale" = false ] && echo true || echo false)" --arg icon "$icon" '
      { id: $c.id, ok: $ok, icon: $icon, expected: $c.expected, reasons: ($c.reasons // []),
        stale: $c.stale,
        result: { outcome: $outcome,
                  attempts: [$tries | splits("\n") | select(. != "") | split("\t")
                             | { outcome: .[0], seconds: (.[1] | tonumber) }] } }' >"$tmp/$i.json"

  local title="$icon $id: $outcome (${seconds}s"
  [ $attempts -gt 1 ] && title="$title, $attempts attempts"
  title="$title)"
  [ "$expected" = fail ] && title="$title, expected to fail"
  local stale_msg="catalog.json records a different expectation: run tests/catalog/generate.sh"
  {
    flock 9
    if [ -n "$GHA" ]; then
      echo "::group::$title"
      if [ -s "$steps" ]; then
        echo "Steps:"
        step_list "$steps"
        echo
      fi
      cat "$all"
      echo "::endgroup::"
      if [ $ok = false ]; then
        echo "::error title=$id::expected to ${expected}, but $outcome ($attempts attempts)"
      elif [ $attempts -gt 1 ]; then
        echo "::warning title=$id::flaky: did what was expected only on attempt $attempts"
      fi
      [ "$stale" = true ] && echo "::error title=$id::$stale_msg"
    else
      echo "$title"
      step_list "$steps" | grep "✗"
      [ $ok = false ] && tail -n 40 "$log" | sed 's/^/    /'
      [ "$stale" = true ] && echo "    $stale_msg"
    fi
  } 9>"$tmp/lock"
  # The end of a failed case's log, for the summary.
  [ $ok = false ] && tail -n 40 "$log" >"$tmp/$i.tail"
  return 0
}
export -f run_case

seq 0 $((count - 1)) | xargs -P "$JOBS" -I{} bash -c 'run_case {}'

all=$(jq -s . "$tmp"/[0-9]*.json)
unexpected=$(jq '[.[] | select(.ok | not)] | length' <<<"$all")

nixpkgs=$(jq -r '.nodes[.nodes.root.inputs.nixpkgs].locked.rev' "$repo/flake.lock")
jq --arg rev "$(git -C "$repo" rev-parse HEAD)" --arg nixpkgs "$nixpkgs" \
  --arg suite "$suite" --arg system "$SYSTEM" --arg finished "$(date -u +%Y-%m-%dT%H:%M:%SZ)" '
    { version: 1, suite: $suite,
      revisions: { "netns-nixos": $rev, nixpkgs: $nixpkgs },
      system: $system, finished: $finished,
      cases: (map({ key: .id, value: .result }) | from_entries) }' <<<"$all" >"$results"

passed=$(jq '[.[] | select(.ok and .expected == "pass")] | length' <<<"$all")
failed=$(jq '[.[] | select(.ok and .expected == "fail")] | length' <<<"$all")
retried=$(jq '[.[] | select(.result.attempts | length > 1)] | length' <<<"$all")
line="$passed passed, $failed failed as expected, $unexpected unexpected"
[ "$retried" -gt 0 ] && line="$line, $retried retried"
echo "$suite / $set: $line. Results: $results"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "<details$([ "$unexpected" -gt 0 ] && echo " open")><summary><b>$set</b>: $line</summary>"
    echo
    for f in "$tmp"/[0-9]*.json; do
      i=$(basename "$f" .json)
      jq -r '
        "<details><summary>\(.icon) <code>\(.id)</code>: \(.result.outcome) (\([.result.attempts[].seconds] | add)s\(.result.attempts | if length > 1 then ", \(length) attempts" else "" end))</summary>\n",
        "Expected to \(.expected).",
        (if .stale then "**catalog.json records a different expectation: run tests/catalog/generate.sh.**" else empty end),
        (.result.attempts | if length > 1 then "Attempts: " + (map("\(.outcome) (\(.seconds)s)") | join(", ")) + "." else empty end),
        (.reasons | map("- " + .) | if length > 0 then "\nReasons:\n" + join("\n") else empty end)' "$f"
      if [ -s "$tmp/$i.steps" ]; then
        printf '\nSteps:\n\n'
        step_list "$tmp/$i.steps" | sed 's/^  /- /'
      fi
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
