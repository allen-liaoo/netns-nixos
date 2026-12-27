"""The results page (design/testing/results.md), from a coverage.json
(tests/schemas/coverage.schema.json): each suite's latest run, the coverage
of every option, and every case with its result: its expectation (as
docs/design/testing/index.md explains them) against what its test did.

Usage: results.py <coverage.json> > results.md
"""

import html
import json
import re
import sys
from collections import Counter, defaultdict

GITHUB = "https://github.com/allen-liaoo/netns-nixos"
NIXPKGS = "https://github.com/NixOS/nixpkgs"

# The suites' CI workflows (.github/workflows/<suite>.yml), whose status
# badges head the page, as in the README.
WORKFLOWS = ("netns", "netns-extras", "upstream")

# The expectations (catalog.schema.json) of a case expected to work.
WORKING = ("works", "works-anyway")

# What a case's test did, in the order the summary lists them.
OUTCOMES = ("pass", "fail", "errors", "didn't run")

# What each expectation says its case's test does, in the order the summary
# lists the expectations.
EXPECTED_OUTCOME = {
    "works": "pass",
    "works-anyway": "pass",
    "unsupported": "fail",
    "known-issue": "fail",
    "rejected": "errors",
    "untriaged": "didn't run",
}

# What the options' coverage can be, in the order the summary lists them.
SUPPORTED = "✅ supported"
BROKEN = "⚠️ failing"
UNSUPPORTED = "❌ not supported"
UNTESTED = "⬜ untested"

# An option is supported when more than this share of the triaged cases
# that set it got an expected result.
THRESHOLD = 0.9

# The sections of an option's bar: the cases that set it, by result, with
# their colors.
SECTIONS = (("expected", "#43a047"), ("unexpected", "#e53935"), ("untriaged", "#9e9e9e"))

SCOPES = {
    "namespace": (
        "Namespace options",
        "`networking.*` options set in a namespace's `config`, grouped by option.",
    ),
    "module": ("This module's options", "The options this repository adds to NixOS."),
}


def expected_to_work(case):
    return case["expectation"] in WORKING


def outcome(case):
    """What the case's test did, one of OUTCOMES. A case with no outcome, or
    a skipped one, didn't run."""
    return {"passed": "pass", "failed": "fail", "error": "errors"}.get(case.get("outcome"), "didn't run")


def result(case):
    """The case's result: "untriaged", or whether what its test did is what
    its expectation says, with what it did, as in "expected (pass)"."""
    if case["expectation"] == "untriaged":
        return "untriaged"
    did = outcome(case)
    return "{} ({})".format("expected" if did == EXPECTED_OUTCOME[case["expectation"]] else "unexpected", did)


def section(case):
    """The section of an option's bar the case is in (SECTIONS)."""
    return result(case).split(" ")[0]


def coverage(cases):
    """An option's coverage, from the cases that set it: its label, and the
    share of the triaged ones whose result was expected (None if none are)."""
    sections = Counter(section(c) for c in cases)
    triaged = sections["expected"] + sections["unexpected"]
    if not triaged:
        return UNTESTED, None
    share = sections["expected"] / triaged
    # A case expected not to work that fails says nothing for the option.
    if not any(expected_to_work(c) for c in cases):
        return UNSUPPORTED, share
    return (SUPPORTED if share > THRESHOLD else BROKEN), share


def bar(cases, share):
    """An option's bar, from the cases that set it, by id, with the share
    coverage() gives: one colored section per result, as wide as its number
    of cases, listing them when hovered. Clicked or tapped, as on a touch
    screen, which can't hover, it lists them all, linked to their rows."""
    parts = defaultdict(list)
    for i, c in sorted(cases.items()):
        r = result(c)
        parts[section(c)].append((i, r.split(" ", 1)[1] if r.startswith("unexpected") else ""))
    shown = [(name, color, parts[name]) for name, color in SECTIONS if parts[name]]

    def heading(name, ids):
        return "{} {}".format(len(ids), name)

    spans = "".join(
        '<span title="{}" style="flex:{};background:{}"></span>'.format(
            html.escape(heading(name, ids) + ": " + ", ".join((i + " " + why).strip() for i, why in ids)),
            len(ids),
            color,
        )
        for name, color, ids in shown
    )
    summary = (
        '<span style="display:inline-flex;width:8em;height:.8em;vertical-align:middle;'
        'border-radius:.2em;overflow:hidden">{}</span>'.format(spans)
    )
    if share is not None:
        summary += " {:.0f}%".format(100 * share)
    lists = "".join(
        "<p><strong>{}:</strong> {}</p>".format(
            heading(name, ids),
            ", ".join(
                '<a href="#{}"><code>{}</code></a>{}'.format(anchor(i), html.escape(i), " " + why if why else "")
                for i, why in ids
            ),
        )
        for name, _, ids in shown
    )
    return '<details class="cases"><summary>{}</summary>{}</details>'.format(summary, lists)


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
    for name in WORKFLOWS:
        url = "{}/actions/workflows/{}.yml".format(GITHUB, name)
        w("[![{0}]({1}/badge.svg)]({1})".format(name, url))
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
    w(
        "Each case has an expectation, which says what its test should do. A case's result is "
        "*expected* when its test did what the expectation says, and *unexpected* (❗) when it "
        "didn't. The table counts the cases by their expectation and by what their test did. In "
        "each row, the count in bold is the expected one. [Testing](index.md#expectations) "
        "explains each expectation and each result."
    )
    w("")
    counts = Counter((c["expectation"], outcome(c)) for c in cases.values())

    def count(expectation, did):
        n = counts.get((expectation, did), 0)
        if did == EXPECTED_OUTCOME[expectation]:
            return "**{}**".format(n)
        return "❗ {}".format(n) if n else "0"

    w("| Expectation ↓ / Result → | " + " | ".join(OUTCOMES) + " |")
    w("|---|" + "---|" * len(OUTCOMES))
    for expectation in EXPECTED_OUTCOME:
        w("| {} | ".format(expectation) + " | ".join(count(expectation, did) for did in OUTCOMES) + " |")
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
        covs[scope] = {o: coverage([cases[c] for c in v["cases"]])[0] for o, v in index.items()}
    w("| Status | " + " | ".join(SCOPES[s][0] for s in data["options"]) + " |")
    w("|---|" + "---|" * len(data["options"]))
    for kind in (SUPPORTED, BROKEN, UNSUPPORTED, UNTESTED):
        w("| {} | ".format(kind) + " | ".join(str(Counter(covs[s].values()).get(kind, 0)) for s in data["options"]) + " |")
    w("")

    # Options.
    w("## Options")
    w("")
    w(
        "**Cases** counts the cases that set each option, and the bar shows them by result: "
        "expected (green), unexpected (red) and untriaged (grey). Hover over a section to list its cases, "
        "or click or tap the bar to list them all. The percentage is "
        "the share of the triaged cases whose result was expected. An option's status is **supported** "
        "when that's over 90% and a case expected to work sets it, **failing** when it's 90% or "
        "less, **not supported** when only cases expected not to work set it, and **untested** "
        "when no triaged case sets it."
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
            if group:
                n = sum(1 for o in names if covs[scope][o] == SUPPORTED)
                w("#### " + (group if group == OTHER else "`{}`".format(group)))
                w("")
                w("{} of {} supported.".format(n, len(names)))
                w("")
            w("| Option | Cases | Coverage | Status |")
            w("|---|--:|---|---|")
            for o in names:
                setting = {i: cases[i] for i in index[o]["cases"]}
                label, share = coverage(list(setting.values()))
                w("| `{}` | {} | {} | {} |".format(cell(o), len(setting), bar(setting, share) if setting else "", label))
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

    def adjustment_table(internal):
        w("| Adjustment | Kind | What it does |")
        w("|---|---|---|")
        for name, a in sorted(data["adjustments"].items()):
            # coverage.json from before the field: all user-facing.
            if a.get("internal", False) == internal:
                w('| <a id="adjustment-{0}"></a>`{0}` | {1} | {2} |'.format(name, a["kind"], cell(a["description"])))
        w("")

    w("### User-facing")
    w("")
    w("What a user has to write too, for the same configuration.")
    w("")
    adjustment_table(False)
    w("### Internal")
    w("")
    w("Needed only because of how the harness runs the test. Users don't need them.")
    w("")
    adjustment_table(True)

    sys.stdout.write("\n".join(out))


REVISIONS = {}

if __name__ == "__main__":
    main(sys.argv[1])
