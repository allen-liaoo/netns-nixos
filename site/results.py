"""The results page (testing/results.md), from a coverage.json
(tests/schemas/coverage.schema.json): each suite's latest run, the coverage
of every option, and every case with its result: its expectation (as
docs/testing/index.md explains them) against what its test did.

Usage: results.py <coverage.json> > results.md
"""

import html
import json
import re
import sys
from collections import Counter, defaultdict

GITHUB = "https://github.com/allen-liaoo/netns-nixos"
NIXPKGS = "https://github.com/NixOS/nixpkgs"

# The expectations (catalog.schema.json) of a case expected to work.
WORKING = ("works", "works-anyway")

# A case's result is its expectation against what its test did:
# "expected (pass)", "unexpected (errors)", ... or "untriaged". The summary
# counts them by what the test did, in this order.
OUTCOMES = ("pass", "fail", "errors", "didn't run", "untriaged")

# What the options' coverage can be, in the order the summary lists them.
SUPPORTED = "✅ supported"
BROKEN = "⚠️ failing"
UNSUPPORTED = "❌ not supported"
UNTESTED = "⬜ untested"

SCOPES = {
    "namespace": (
        "Namespace options",
        "`networking.*` options set in a namespace's `config`, grouped by option.",
    ),
    "module": ("This module's options", "The options this repository adds to NixOS."),
}


def expected_to_work(case):
    return case["expectation"] in WORKING


def result(case):
    """The case's result, one of RESULTS."""
    if case["expectation"] == "untriaged":
        return "untriaged"
    outcome = case.get("outcome")
    if outcome in (None, "skipped"):
        return "unexpected (didn't run)"
    if outcome == "error":
        return "unexpected (errors)"
    passed = outcome == "passed"
    return "{} ({})".format(
        "expected" if passed == expected_to_work(case) else "unexpected",
        "pass" if passed else "fail",
    )


def coverage(cases):
    """An option's coverage, from the cases that set it."""
    triaged = [c for c in cases if c["expectation"] != "untriaged"]
    proving = [c for c in triaged if expected_to_work(c)]
    if proving:
        # A case expected to work shows the option works, unless its last
        # run failed.
        if all(c.get("outcome") not in (None, "passed", "skipped") for c in proving):
            return BROKEN
        return SUPPORTED
    if triaged:
        return UNSUPPORTED
    return UNTESTED


# The group of options that are alone in theirs.
OTHER = "Other options"


def option_groups(index):
    """Options by their first two segments (networking.interfaces, ...), with
    those alone in their group together under OTHER."""
    groups = defaultdict(list)
    for name, opt in index.items():
        groups[".".join(opt["loc"][:2])].append(name)
    out = defaultdict(list)
    for key, names in groups.items():
        out[key if len(names) > 1 else OTHER].extend(names)
    return out


def anchor(case_id):
    return "case-" + re.sub(r"[^a-z0-9]+", "-", case_id.lower()).strip("-")


def cell(text):
    """Text for a table cell."""
    return " ".join(str(text).split()).replace("|", "\\|")


def details(summary, lines):
    """A collapsible block in a table cell, in HTML (Markdown isn't read there)."""
    body = "".join("<p>{}</p>".format(html.escape(" ".join(l.split()))) for l in lines)
    return "<details><summary>{}</summary>{}</details>".format(html.escape(summary), body).replace("|", "&#124;")


def case_link(case_id):
    return "[`{}`](#{})".format(case_id, anchor(case_id))


def result_cell(case):
    text = result(case)
    if text.startswith("unexpected"):
        text = "❗ " + text
    attempts = len(case.get("attempts", []))
    if attempts > 1:
        text += ", retried {}×".format(attempts)
    if case.get("log"):
        text = "[{}]({})".format(text, case["log"])
    return text


def notes(case):
    out = []
    for a in case.get("adjustments", []):
        out.append("[`{}`](#adjustment-{})".format(a, a))
    if "knownIssue" in case:
        k = case["knownIssue"]
        out.append(details("Known issue", ["Checks: " + k["checks"], "Reason: " + k["reason"]]))
    elif case.get("reasons"):
        n = len(case["reasons"])
        out.append(details("{} reason{}".format(n, "" if n == 1 else "s"), case["reasons"]))
    if "ignoreWarnings" in case:
        k = case["ignoreWarnings"]
        out.append(
            details(
                "Ignored warnings",
                ["Checks: " + k["checks"], "Why the warnings don't matter: " + k["why"]]
                + ["Ignored warning: " + w for w in k["warnings"]],
            )
        )
    return " ".join(out)


def source(case):
    """The file a case is defined in, as a link."""
    f = case["files"][0]
    if case["repo"] == "nixpkgs":
        return "{}/blob/{}/{}".format(NIXPKGS, REVISIONS.get("nixpkgs", "master"), f)
    return "{}/blob/{}/{}".format(GITHUB, REVISIONS.get("netns-nixos", "main"), f)


def main(path):
    global REVISIONS
    data = json.load(open(path, encoding="utf-8"))
    cases = data["cases"]
    REVISIONS = data["revisions"]
    out = []
    w = out.append

    w("# Results")
    w("")
    w(
        "Every test case with its result, and the [coverage](coverage.md) of "
        "every option. Generated from the coverage data of commit "
        "[`{0:.12}`]({1}/commit/{0}).".format(REVISIONS["netns-nixos"], GITHUB)
    )
    w("")
    w(
        "A case expected not to work only has to fail, so its test is stopped after 5 minutes "
        "instead of the usual hour. A test that would pass, but takes longer than that, counts "
        "as failed. A VM test that doesn't do what's expected is run again, so "
        "that a flaky test doesn't fail the run: its result then says how many attempts it took, "
        "as in *expected (pass), retried 2×*."
    )
    w("")

    # The suites' runs.
    suites = data["suites"]
    if suites:
        w(
            "The tests run in groups called suites: `netns` and `netns-extras` for this "
            "repository's tests, and `upstream` for NixOS's. A suite runs only when something it "
            "depends on changes, so the suites' last runs can be from different commits."
        )
        w("")
        w("| Suite | Commit | Finished |")
        w("|---|---|---|")
        for name, s in sorted(suites.items()):
            rev = s["revisions"]["netns-nixos"]
            w("| {} | [`{:.12}`]({}/commit/{}) | {} |".format(name, rev, GITHUB, rev, s.get("finished", "")))
    else:
        w('!!! note "No results"')
        w("    No tests have run for this data, so no case has a test result.")
    w("")

    # Summary.
    w("## Summary")
    w("")
    w("### By case")
    w("")
    results = Counter(result(c) for c in cases.values())

    def count(row, outcome):
        if outcome == "untriaged":
            # Untriaged cases aren't run, as expected.
            key = "untriaged" if row == "expected" else None
        elif row == "expected" and outcome in ("errors", "didn't run"):
            # A case that's run is never expected to error or not run.
            key = None
        else:
            key = "{} ({})".format(row, outcome)
        return "-" if key is None else str(results.get(key, 0))

    w("| | " + " | ".join(OUTCOMES) + " |")
    w("|---|" + "---|" * len(OUTCOMES))
    for row, label in (("expected", "expected"), ("unexpected", "❗ unexpected")):
        w("| {} | ".format(label) + " | ".join(count(row, o) for o in OUTCOMES) + " |")
    w("")
    for label, ids in (
        ("Unexpected", [i for i, c in cases.items() if result(c).startswith("unexpected")]),
        ("Retried", [i for i, c in cases.items() if len(c.get("attempts", [])) > 1]),
    ):
        if ids:
            w("{}: {}.".format(label, ", ".join(case_link(i) for i in sorted(ids))))
            w("")

    w("### By option")
    w("")
    covs = {}
    for scope, index in data["options"].items():
        covs[scope] = {o: coverage([cases[c] for c in v["cases"]]) for o, v in index.items()}
    w("| Coverage | " + " | ".join(SCOPES[s][0] for s in data["options"]) + " |")
    w("|---|" + "---|" * len(data["options"]))
    for kind in (SUPPORTED, BROKEN, UNSUPPORTED, UNTESTED):
        w("| {} | ".format(kind) + " | ".join(str(Counter(covs[s].values()).get(kind, 0)) for s in data["options"]) + " |")
    w("")

    # Options.
    w("## Options")
    w("")
    w(
        "An option is **supported** when a case that sets it is expected to work (and passed, if "
        "it has a result), **failing** when those cases failed their last run, **not supported** "
        "when only cases expected not to work set it, and **untested** when no case that's run "
        "sets it. A case's reasons not to work may be about another option it sets: see each "
        "case's reasons."
    )
    w("")
    for scope, index in data["options"].items():
        title, intro = SCOPES[scope]
        w("### " + title)
        w("")
        w(intro)
        w("")
        groups = option_groups(index) if scope == "namespace" else {"": list(index)}
        for group, names in sorted(groups.items(), key=lambda g: (g[0] == OTHER, g[0])):
            names.sort()
            indent = ""
            if group:
                n = sum(1 for o in names if covs[scope][o] == SUPPORTED)
                title = group if group == OTHER else "`{}`".format(group)
                w('??? note "{}: {} of {} supported"'.format(title, n, len(names)))
                indent = "    "
                w("")
            w(indent + "| Option | Coverage | Cases expected to work | Others |")
            w(indent + "|---|---|---|---|")
            for o in names:
                ids = index[o]["cases"]
                proving = [i for i in ids if expected_to_work(cases[i])]
                shown = ", ".join(case_link(i) for i in proving[:5])
                if len(proving) > 5:
                    shown += ", and {} more".format(len(proving) - 5)
                others = Counter(result(cases[i]) for i in ids if not expected_to_work(cases[i]))
                other = ", ".join("{} {}".format(n, s) for s, n in sorted(others.items()))
                w(indent + "| `{}` | {} | {} | {} |".format(cell(o), covs[scope][o], shown, other))
            w("")

    # Cases.
    w("## Cases")
    w("")
    def case_table(ids):
        w("| Case | Result | Notes |")
        w("|---|---|---|")
        for i in sorted(ids):
            c = cases[i]
            w(
                '| <a id="{}"></a>[`{}`]({}) | {} | {} |'.format(
                    anchor(i), i, source(c), result_cell(c), notes(c)
                )
            )
        w("")

    ours = [i for i, c in cases.items() if c["type"] != "upstream"]
    # Upstream cases by the test file they're in, under nixos/tests.
    upstream = defaultdict(list)
    for i, c in cases.items():
        if c["type"] == "upstream":
            upstream[c["files"][0].removeprefix("nixos/tests/")].append(i)

    w("### This repository's tests")
    w("")
    case_table(ours)
    w("### Upstream tests")
    w("")
    w("NixOS's own tests, by their file under `nixos/tests`. See [Upstream tests](upstream.md).")
    w("")
    for f in sorted(upstream):
        w("#### `{}`".format(f))
        w("")
        case_table(upstream[f])

    # Adjustments.
    w("## Adjustments")
    w("")
    w("What a case's adjustments do to it. See [Upstream tests](upstream.md#adjustments).")
    w("")
    w("| Adjustment | Kind | What it does |")
    w("|---|---|---|")
    for name, a in sorted(data["adjustments"].items()):
        w('| <a id="adjustment-{0}"></a>`{0}` | {1} | {2} |'.format(name, a["kind"], cell(a["description"])))
    w("")

    sys.stdout.write("\n".join(out))


REVISIONS = {}

if __name__ == "__main__":
    main(sys.argv[1])
