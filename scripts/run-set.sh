#!/usr/bin/env bash
# Runs one set of a test suite (tests/sets.nix): builds each case, compares what
# it did with what it was expected to do, and reports. Exits non-zero if any
# case did something else.
#
# Usage: nix run .#run-set -- <suite> <set> [results.json]
#   e.g. nix run .#run-set -- upstream nat
#
# Packaged as a flake app (default.nix); it works on the working tree it's run in.
#
# Environment:
#   SYSTEM  the system to run for (default: x86_64-linux)
#   JOBS    cases built at once (default: 2). An upstream case's evaluation
#           alone takes about 7 GB.
#   RETRIES times a VM or upstream case is built again if it doesn't do what
#           was expected (default: 1), so a flaky test doesn't fail the run.
#           The result counts the attempts and keeps the last one's outcome.
#           An eval case or a rejected upstream case isn't retried:
#           evaluation is deterministic.
#   FLAKE   the flake (default: the working tree as a path: flake, so files git
#           doesn't track yet count)
#
# Writes the set's results (tests/schemas/results.schema.json) to
# results.json (default: results-<suite>-<set>.json, / in <set> as -). On
# GitHub Actions, each case's log is a collapsible group and the step
# summary gets the set, with its cases collapsible under it.
#
# A case's outcome (results.schema.json) is what its test did, whatever the
# case is expected to do. Each attempt first builds everything but the test
# itself, then the test:
#   error    the first step failed: the test couldn't be evaluated or built
#            (a VM test's driver and VMs; an eval check's steps).
#   passed   the test ran and succeeded.
#   failed   the test ran and didn't: a check failed, a VM didn't boot, or it
#            ran out of time (an eval check: one of its steps failed).
#   skipped  nix refused to build a VM test here (no KVM), so it didn't run.
# A case did what was expected when it's expected to work and passed, is
# expected not to work and failed, or is rejected (the module refuses its
# configuration with an assertion) and errors. Anything else fails the run.
#
# What a case is expected to do is evaluated, an upstream case's one case at a
# time before it's built (its `check`, tests/sets.nix). A case whose
# expectation doesn't hold isn't built, and fails. Nor is a rejected case
# whose expectation holds: the check found the assertions it fails, so the
# check is its one attempt, and errors. The results don't repeat
# the expectation: the coverage data takes it from catalog.json. So a case
# whose expectation catalog.json records differently fails too, whatever it
# did, until catalog.json is regenerated (nix run .#generate-catalog).
set -uo pipefail

if [ $# -lt 2 ]; then
  echo "Usage: run-set <suite> <set> [results.json] (see scripts/run-set.sh)" >&2
  exit 2
fi

repo=$(git rev-parse --show-toplevel)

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

# One attempt at building case $1 of type $2, logging to $3: its outcome.
attempt() {
  local inst=$1 type=$2 log=$3
  if [ "$type" = eval ]; then
    # An eval check's steps evaluate even when its tests fail (tests/lib/eval.nix),
    # and building it fails if any did.
    nix eval --json "$FLAKE#$inst.steps" >"$log.steps" 2>"$log" || { echo error; return; }
    nix build -L --no-link "$FLAKE#$inst" >>"$log" 2>&1 && { echo passed; return; }
    if jq -e 'any(.passed | not)' "$log.steps" >/dev/null; then echo failed; else echo error; fi
  else
    # The driver holds the VMs' systems: everything but running the test.
    nix build -L --no-link "$FLAKE#$inst.driver" >"$log" 2>&1 || { echo error; return; }
    nix build -L --no-link "$FLAKE#$inst" >>"$log" 2>&1 && { echo passed; return; }
    # Nix refuses before any builder runs when this machine lacks the
    # system features VM tests need (kvm, nixos-test).
    if grep -q "is required to build '" "$log"; then echo skipped; else echo failed; fi
  fi
}
export -f attempt

# Builds case number $1 (again, up to RETRIES times, while it doesn't do
# what was expected), then prints its log and result in one piece.
run_case() {
  local i=$1 c id inst expectation expected type outcome ok attempts=0 start
  c=$(jq -c ".[$i]" "$tmp/cases.json")
  id=$(jq -r .id <<<"$c")
  inst=$(jq -r .installable <<<"$c")
  expectation=$(jq -r .expectation <<<"$c")
  # What the test should do: pass (works and works-anyway, tests/sets.nix),
  # error (rejected), or fail.
  case "$expectation" in
    works | works-anyway) expected=pass ;;
    rejected) expected=error ;;
    *) expected=fail ;;
  esac
  type=$(jq -r .type <<<"$c")
  local log="$tmp/$i.log"     # the last attempt's
  local all="$tmp/$i.all.log" # every attempt's
  local tries="$tmp/$i.tries" # every attempt's outcome and seconds

  : >"$all"
  : >"$tries"

  # An upstream case's expectation is checked by evaluating its reasons not to
  # work (`check`, tests/sets.nix), here and not in the set's listing, so only
  # one case's evaluation is in memory per job. If it doesn't hold, the case
  # isn't built: a rejected case's build would error either way.
  #
  # Nor is a rejected case whose expectation holds: its reasons are the
  # assertions its nodes fail (suites/upstream), so building its test could
  # only evaluate them again and error. Its one attempt is the check.
  local check reasons='[]' holds=true build=true
  check=$(jq -r '.check // empty' <<<"$c")
  if [ -n "$check" ]; then
    start=$SECONDS
    if nix eval --json "$FLAKE#$check" >"$tmp/$i.reasons" 2>"$log"; then
      reasons=$(cat "$tmp/$i.reasons")
      if [ "$expected" = error ] && jq -e 'length > 0' <<<"$reasons" >/dev/null; then
        build=false
        outcome=error
        ok=true
        attempts=1
        printf "error\t%s\n" $((SECONDS - start)) >>"$tries"
        { echo "──── it fails the assertions it lists, so its test can't be evaluated: not built"; cat "$log"; } >>"$all"
      fi
    else
      holds=false
      build=false
      outcome=error
      ok=false
      attempts=1
      printf "error\t%s\n" $((SECONDS - start)) >>"$tries"
      { echo "──── its expectation doesn't hold (tests/suites/upstream/cases.nix)"; cat "$log"; } >>"$all"
    fi
  fi

  while [ $build = true ]; do
    attempts=$((attempts + 1))
    start=$SECONDS
    outcome=$(attempt "$inst" "$type" "$log")
    # A skipped case has no attempts (results.schema.json).
    [ "$outcome" != skipped ] && printf "%s\t%s\n" "$outcome" $((SECONDS - start)) >>"$tries"
    case "$expected/$outcome" in
      pass/passed | fail/failed | error/error) ok=true ;;
      *) ok=false ;;
    esac
    if [ $attempts -gt 1 ] || [ $ok = false ]; then
      echo "──── attempt $attempts: $outcome" >>"$all"
    fi
    cat "$log" >>"$all"
    if [ $ok = true ] || [ "$type" = eval ] || [ "$expected" = error ] || [ "$outcome" = skipped ] || [ $attempts -gt "$RETRIES" ]; then
      break
    fi
  done
  local seconds
  seconds=$(awk -F"\t" "{ s += \$2 } END { print s + 0 }" "$tries")

  # The case's steps, one "passed|failed<TAB>name" per line: an eval check's
  # tests (tests/lib/eval.nix), or a VM test's subtests, from the driver's log
  # ("[1.2s] subtest: <name>", then "[3.4s] (finished: subtest: <name>, in
  # 2.2 seconds)" unless it failed). A cached build prints no log, so that
  # comes from the store.
  local steps="$tmp/$i.steps"
  if [ "$type" = eval ]; then
    nix eval --json "$FLAKE#$inst.steps" 2>/dev/null \
      | jq -r '.[] | "\(if .passed then "passed" else "failed" end)\t\(.name)"' >"$steps"
  else
    local src=$log
    if ! grep -q '] subtest: ' "$log" && [ "$outcome" = passed ]; then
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
  # A case whose expectation catalog.json records differently (tests/sets.nix)
  # fails too, whatever it did: the coverage data would be wrong. That's
  # unknown when the expectation doesn't hold.
  local stale=false
  if [ $holds = true ]; then
    stale=$(jq -n --argjson c "$c" --argjson reasons "$reasons" \
      '$c.catalog.expectation != $c.expectation or $c.catalog.reasons != $reasons')
  fi
  local icon
  if [ $ok = false ] || [ "$stale" = true ]; then
    icon="❌"
  elif [ "$expected" != pass ]; then
    icon="☑️"
  else
    icon="✅"
  fi

  jq -n --argjson c "$c" --arg outcome "$outcome" --arg expected "$expected" --rawfile tries "$tries" \
    --argjson reasons "$reasons" --argjson stale "$stale" \
    --argjson ok "$([ $ok = true ] && [ "$stale" = false ] && echo true || echo false)" --arg icon "$icon" '
      { id: $c.id, ok: $ok, icon: $icon, expectation: $c.expectation, expected: $expected, reasons: $reasons,
        stale: $stale,
        result: ({ outcome: $outcome,
                   attempts: [$tries | splits("\n") | select(. != "") | split("\t")
                              | { outcome: .[0], seconds: (.[1] | tonumber) }] }
                 | if .attempts == [] then del(.attempts) end) }' >"$tmp/$i.json"

  local title="$icon $id: $outcome (${seconds}s"
  [ $attempts -gt 1 ] && title="$title, $attempts attempts"
  title="$title)"
  [ "$expectation" != works ] && title="$title, $expectation"
  local stale_msg="catalog.json records a different expectation: regenerate it with nix run .#generate-catalog"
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
      if [ $holds = false ]; then
        echo "::error title=$id::its expectation doesn't hold: see tests/suites/upstream/cases.nix and the log"
      elif [ $ok = false ]; then
        echo "::error title=$id::expected: $expectation, but $outcome ($attempts attempts)"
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
rejected=$(jq '[.[] | select(.ok and .expected == "error")] | length' <<<"$all")
retried=$(jq '[.[] | select((.result.attempts // []) | length > 1)] | length' <<<"$all")
line="$passed passed, $failed failed as expected"
[ "$rejected" -gt 0 ] && line="$line, $rejected rejected as expected"
line="$line, $unexpected unexpected"
[ "$retried" -gt 0 ] && line="$line, $retried retried"
echo "$suite / $set: $line. Results: $results"

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "<details$([ "$unexpected" -gt 0 ] && echo " open")><summary><b>$set</b>: $line</summary>"
    echo
    for f in "$tmp"/[0-9]*.json; do
      i=$(basename "$f" .json)
      jq -r '
        "<details><summary>\(.icon) <code>\(.id)</code>: \(.result.outcome) (\([(.result.attempts // [])[].seconds] | add // 0)s\(.result.attempts // [] | if length > 1 then ", \(length) attempts" else "" end))</summary>\n",
        "Expectation: \(.expectation).",
        (if .stale then "**catalog.json records a different expectation: regenerate it with nix run .#generate-catalog.**" else empty end),
        (.result.attempts // [] | if length > 1 then "Attempts: " + (map("\(.outcome) (\(.seconds)s)") | join(", ")) + "." else empty end),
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
