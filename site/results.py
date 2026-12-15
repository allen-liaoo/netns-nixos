"""The results page (testing/results.md), from a coverage.json
(tests/schemas/coverage.schema.json): each suite's latest run, the coverage
of every option, and every case with its status and result. The statuses are
those docs/testing/index.md explains.

Usage: results.py <coverage.json> > results.md
"""

import html
import json
import re
import sys
from collections import Counter, defaultdict

GITHUB = "https://github.com/allen-liaoo/netns-nixos"
NIXPKGS = "https://github.com/NixOS/nixpkgs"

# How a case is expected to do, as docs/testing/index.md names it.
PASSING, FAILING, KNOWN_FAIL, KNOWN_PASS, UNTRIAGED = (
    "passing",
    "failing",
    "known-fail",
    "known-pass",
    "untriaged",
)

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


def status(case):
    expected = case.get("expected")
    if expected is None:
        return UNTRIAGED
    if expected == "fail":
        return KNOWN_FAIL if "knownFailure" in case else FAILING
    return KNOWN_PASS if "knownPass" in case else PASSING


def expects_pass(case):
    return case.get("expected") == "pass"


def unexpected(case):
    """Whether the case's last result isn't what it's expected to do."""
    outcome = case.get("outcome")
    if outcome is None or outcome == "skipped":
        return False
    if expects_pass(case):
        return outcome != "passed"
    return outcome == "passed"


def coverage(cases):
    """An option's coverage, from the cases that set it."""
    triaged = [c for c in cases if c.get("expected")]
    proving = [c for c in triaged if expects_pass(c)]
    if proving:
        # A case that should pass shows the option works, unless its last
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


def result(case):
    outcome = case.get("outcome")
    if outcome is None:
        return "not run"
    text = outcome
    attempts = case.get("attempts", [])
    if len(attempts) > 1:
        text += " ({} attempts)".format(len(attempts))
    if unexpected(case):
        text = "⚠️ " + text
    if case.get("log"):
        text = "[{}]({})".format(text, case["log"])
    return text


def notes(case):
    out = []
    for a in case.get("adjustments", []):
        out.append("[`{}`](#adjustment-{})".format(a, a))
    if "knownFailure" in case:
        k = case["knownFailure"]
        out.append(details("Known failure", ["Checks: " + k["checks"], "Reason: " + k["reason"]]))
    elif case.get("reasons"):
        n = len(case["reasons"])
        out.append(details("{} reason{}".format(n, "" if n == 1 else "s"), case["reasons"]))
    if "knownPass" in case:
        k = case["knownPass"]
        out.append(
            details(
                "Passes despite warnings",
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
        "Every test case with its [status](index.md#statuses) and its last result, and the "
        "[coverage](coverage.md) of every option. Generated from the coverage data of commit "
        "[`{0:.12}`]({1}/commit/{0}).".format(REVISIONS["netns-nixos"], GITHUB)
    )
    w("")

    # The suites' runs.
    suites = data["suites"]
    if suites:
        w("| Suite | Commit | Finished |")
        w("|---|---|---|")
        for name, s in sorted(suites.items()):
            rev = s["revisions"]["netns-nixos"]
            w("| {} | [`{:.12}`]({}/commit/{}) | {} |".format(name, rev, GITHUB, rev, s.get("finished", "")))
        w("")
        w("Each suite runs only when something it depends on changes, so their commits can differ.")
    else:
        w('!!! note "No results"')
        w("    No suite has results in this coverage data, so every case shows only its status.")
    w("")

    # Summary.
    w("## Summary")
    w("")
    counts = Counter(status(c) for c in cases.values())
    w("| Status | Cases |")
    w("|---|---|")
    for s in (PASSING, KNOWN_PASS, FAILING, KNOWN_FAIL, UNTRIAGED):
        w("| {} | {} |".format(s, counts.get(s, 0)))
    flagged = [i for i, c in cases.items() if unexpected(c)]
    retried = [i for i, c in cases.items() if len(c.get("attempts", [])) > 1]
    w("")
    if flagged:
        w("Results that differ from their status: " + ", ".join(case_link(i) for i in sorted(flagged)) + ".")
        w("")
    if retried:
        w("Retried: " + ", ".join(case_link(i) for i in sorted(retried)) + ".")
        w("")

    covs = {}
    for scope, index in data["options"].items():
        covs[scope] = {o: coverage([cases[c] for c in v["cases"]]) for o, v in index.items()}
    w("| Options | " + " | ".join(SCOPES[s][0] for s in data["options"]) + " |")
    w("|---|" + "---|" * len(data["options"]))
    for kind in (SUPPORTED, BROKEN, UNSUPPORTED, UNTESTED):
        w("| {} | ".format(kind) + " | ".join(str(Counter(covs[s].values()).get(kind, 0)) for s in data["options"]) + " |")
    w("")

    # Options.
    w("## Options")
    w("")
    w(
        "An option is **supported** when a case that sets it is expected to pass (and passed, if it "
        "has a result), **failing** when those cases failed their last run, **not supported** when "
        "only cases expected to fail set it, and **untested** when no case that's run sets it. A "
        "failing case's reasons may be about another option it sets: see each case's reasons."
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
            w(indent + "| Option | Coverage | Cases that pass | Others |")
            w(indent + "|---|---|---|---|")
            for o in names:
                ids = index[o]["cases"]
                proving = [i for i in ids if expects_pass(cases[i])]
                shown = ", ".join(case_link(i) for i in proving[:5])
                if len(proving) > 5:
                    shown += ", and {} more".format(len(proving) - 5)
                others = Counter(status(cases[i]) for i in ids if not expects_pass(cases[i]))
                other = ", ".join("{} {}".format(n, s) for s, n in sorted(others.items()))
                w(indent + "| `{}` | {} | {} | {} |".format(cell(o), covs[scope][o], shown, other))
            w("")

    # Cases.
    w("## Cases")
    w("")
    def case_table(ids):
        w("| Case | Status | Last result | Notes |")
        w("|---|---|---|---|")
        for i in sorted(ids):
            c = cases[i]
            w(
                '| <a id="{}"></a>[`{}`]({}) | {} | {} | {} |'.format(
                    anchor(i), i, source(c), status(c), result(c), notes(c)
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
