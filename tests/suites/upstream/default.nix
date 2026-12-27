# Upstream NixOS VM tests, run with each node's networking inside a network
# namespace (harness.nix).
#
# A case is one pkgs.nixosTests entry. Its id is its attribute path there,
# joined with dots (`networking.scripted.loopback`), and the outputs nest
# cases the same way. The cases are cases.nix's, as the coverage catalog,
# ../../catalog.json, lists them (see ../../catalog/default.nix): cases.nix says
# for each what it runs with and what's expected of it.
{
  pkgs,
  lib,
  netnsModule,
}:
let
  inNamespace = import ./harness.nix { inherit pkgs lib netnsModule; };
  caseLib = import ./lib/case.nix { inherit lib; };

  ids = map (c: c.upstreamAttr) (
    lib.filter (c: c.type == "upstream") (lib.attrValues (lib.importJSON ../../catalog.json).cases)
  );
  entries = caseLib.resolve ids (import ./cases.nix { inherit (caseLib) h; });

  # Seconds. Working cases take 30-60 s, including boot.
  notWorkingTimeout = 300;

  # Whether a case (or its cases.nix entry) is expected to work.
  expectedToWork =
    e:
    lib.elem e.expectation [
      "works"
      "works-anyway"
    ];

  all = lib.mapAttrs (
    id: e:
    let
      path = lib.splitString "." id;
      r = inNamespace e.adjust (lib.getAttrFromPath path pkgs.nixosTests);
    in
    {
      inherit path;
      inherit (e) expectation;
      inherit (r) wrapped explain;
      adjustments = map (a: a.name) e.adjust;
      reasons = reasonsOf id e r;
    }
  ) entries;

  # A triaged case's reasons not to work, from what the harness reports for
  # it (`r`: the assertions it fails, and what's reported unsupported): [ ]
  # for one expected to work. Fails evaluation if that contradicts cases.nix.
  # Only a rejected case's failed assertions are collected here: that
  # evaluates every NixOS assertion of every node, about as costly as the rest
  # of the check. Any other case that fails an assertion errors when it's
  # built, which the runner reports as unexpected.
  reasonsOf =
    id: e: r:
    let
      list = lib.concatStringsSep "; ";
      warnings = r.unsupported;
    in
    if e.expectation == "rejected" then
      let
        failed = r.failedAssertions;
        unlisted = lib.subtractLists e.assertions failed;
        stale = lib.subtractLists failed e.assertions;
      in
      lib.throwIf (unlisted != [ ] || stale != [ ]) (
        "cases.nix: ${id}'s h.rejected doesn't list exactly the assertions it fails."
        + lib.optionalString (unlisted != [ ]) " Add: ${list unlisted}"
        + lib.optionalString (stale != [ ])
          " Remove these, which it doesn't fail (triage it again if it fails none): ${list stale}"
      ) e.assertions
    else if expectedToWork e then
      let
        ignored = if e.ignoreWarnings == null then [ ] else e.ignoreWarnings.warnings;
        isIgnored = w: lib.any (p: lib.hasPrefix p w) ignored;
        stale = lib.filter (p: !lib.any (lib.hasPrefix p) warnings) ignored;
        left = lib.filter (w: !isIgnored w) warnings;
      in
      lib.throwIf (stale != [ ])
        "cases.nix: ${id} no longer gets these ignoreWarnings; remove them: ${list stale}"
        (
          lib.throwIf (left != [ ])
            "cases.nix: ${id} is h.works, but it's reported unsupported: ${list left}. Make it h.unsupported, or, if the test doesn't check what a warning is about, list it in ignoreWarnings."
            [ ]
        )
    else if e.expectation == "unsupported" then
      let
        unlisted = lib.subtractLists e.warnings warnings;
        stale = lib.subtractLists warnings e.warnings;
      in
      lib.throwIf (warnings == [ ])
        "cases.nix: ${id} is h.unsupported, but nothing reports it unsupported any more. Make it h.works, or h.knownIssue if it still fails."
        (
          lib.throwIf (unlisted != [ ] || stale != [ ]) (
            "cases.nix: ${id}'s h.unsupported doesn't list exactly the warnings it gets."
            + lib.optionalString (unlisted != [ ]) " Add: ${list unlisted}"
            + lib.optionalString (stale != [ ]) " Remove these, which it no longer gets: ${list stale}"
          ) e.warnings
        )
    else
      let
        unlisted = lib.subtractLists e.warnings warnings;
        stale = lib.subtractLists warnings e.warnings;
      in
      lib.throwIf (unlisted != [ ] || stale != [ ]) (
        "cases.nix: ${id}'s h.knownIssue doesn't list exactly the warnings it gets."
        + lib.optionalString (unlisted != [ ]) " Add: ${list unlisted}"
        + lib.optionalString (stale != [ ]) " Remove these, which it no longer gets: ${list stale}"
      ) (e.warnings ++ [ e.reason ]);

  # Nests a set keyed by id by the cases' attribute paths.
  nest =
    f: set:
    lib.foldlAttrs (
      acc: _: r:
      lib.recursiveUpdate acc (lib.setAttrByPath r.path (f r))
    ) { } set;
  triaged = lib.filterAttrs (_: r: r.expectation != "untriaged") all;
  working = lib.filterAttrs (_: expectedToWork) triaged;
  # A rejected case is in neither: its test can't be evaluated, so there
  # is nothing to build.
  notWorking = lib.filterAttrs (_: r: !expectedToWork r && r.expectation != "rejected") triaged;

  # A triaged case's test, which fails evaluation if its expectation doesn't
  # hold. A case expected not to work only needs to fail, so a hang ends at a
  # short global timeout instead of the driver's (900 s per wait_until_*). A
  # test that would pass, slower than that, fails.
  test =
    r:
    builtins.seq r.reasons (
      if expectedToWork r then
        r.wrapped
      else
        r.wrapped.extend { modules = [ { globalTimeout = lib.mkForce notWorkingTimeout; } ]; }
    );

  # A case's test, built to succeed only if the test fails. The test itself is
  # a lazy wrapper; testBuildFailure needs the derivation.
  mustFail = r: pkgs.testers.testBuildFailure (test r).config.rawTestDerivation;
in
{
  # Every case, triaged or not, as the harness runs it, without checking
  # its expectation (for triaging).
  cases = nest (r: r.wrapped) all;
  # The cases expected to work, and their ids.
  works = nest test working;
  worksIds = lib.attrNames working;
  # The cases expected not to work, built to succeed only if the test fails.
  notWorking = nest (r: mustFail r // { unsupported = r.reasons; }) notWorking;
  # The ids of the cases not triaged yet.
  untriaged = lib.attrNames (lib.filterAttrs (_: r: r.expectation == "untriaged") all);
  # Per case, the ids of the adjustments (adjustments.nix) it runs with.
  adjustments = nest (r: r.adjustments) all;
  # Per case and node, what the harness does to it (harness.nix `explain`).
  explain = nest (r: r.explain) all;
  # Every triaged case by id: its `expectation` (cases.nix), `reasons` not
  # to work ([ ] when it's expected to work; for a rejected case, the
  # assertions it fails), and its `test`, which the runner
  # (scripts/run-set.sh) builds whatever the case is expected to do. A
  # rejected case's test fails to evaluate.
  triaged = lib.mapAttrs (_: r: {
    inherit (r) expectation reasons;
    test = test r;
  }) triaged;
}
