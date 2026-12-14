# Upstream NixOS VM tests, run with each node's networking inside a network
# namespace (harness.nix).
#
# A case is one pkgs.nixosTests entry. Its id is its attribute path there,
# joined with dots (`networking.scripted.loopback`), and the outputs nest
# cases the same way. The cases are the upstream ones in the coverage
# catalog, ../catalog.json, which maps files.nix to them (see
# ../catalog/default.nix), and cases.nix says for each what it runs with and
# what's expected of it.
{
  pkgs,
  lib,
  netnsModule,
}:
let
  inNamespace = import ./harness.nix { inherit pkgs lib netnsModule; };
  caseLib = import ./lib/case.nix { inherit lib; };

  ids = map (c: c.upstreamAttr) (
    lib.filter (c: c.type == "upstream") (lib.attrValues (lib.importJSON ../catalog.json).cases)
  );
  entries = caseLib.resolve ids (import ./cases.nix { inherit (caseLib) h; });

  # Seconds. Passing cases take 30-60 s, including boot.
  expectedFailureTimeout = 300;

  all = lib.mapAttrs (
    id: e:
    let
      path = lib.splitString "." id;
      r = inNamespace e.adjust (lib.getAttrFromPath path pkgs.nixosTests);
    in
    {
      inherit path;
      inherit (e) expected;
      inherit (r) wrapped explain;
      adjustments = map (a: a.name) e.adjust;
      reasons = reasonsOf id e r.unsupported;
    }
  ) entries;

  # A triaged case's reasons to fail, from what's reported unsupported
  # (`warnings`): [ ] for one expected to pass. Fails evaluation if that
  # contradicts cases.nix.
  reasonsOf =
    id: e: warnings:
    let
      list = lib.concatStringsSep "; ";
    in
    if e.expected == "pass" then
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
            "cases.nix: ${id} is h.pass, but it's reported unsupported: ${list left}. Make it h.fail { because = h.unsupported; }, or, if the test doesn't check what a warning is about, list it in ignoreWarnings."
            [ ]
        )
    else if e.because.kind == "unsupported" then
      lib.throwIf (warnings == [ ])
        "cases.nix: ${id} is h.fail { because = h.unsupported; }, but nothing reports it unsupported any more. Make it h.pass, or h.known if it still fails."
        warnings
    else
      warnings ++ [ e.because.reason ];

  # Nests a set keyed by id by the cases' attribute paths.
  nest =
    f: set:
    lib.foldlAttrs (
      acc: _: r:
      lib.recursiveUpdate acc (lib.setAttrByPath r.path (f r))
    ) { } set;
  triaged = lib.filterAttrs (_: r: r.expected != null) all;
  passing = lib.filterAttrs (_: r: r.expected == "pass") all;
  failing = lib.filterAttrs (_: r: r.expected == "fail") all;

  # A passing case's test, which fails evaluation if its expectation doesn't
  # hold.
  checked = r: builtins.seq r.reasons r.wrapped;

  # A case's test, built to succeed only if the test fails. It only needs to
  # fail, so a hang ends at a short global timeout instead of the driver's
  # (900 s per wait_until_*). A case that passes, slower than that, shows as
  # failing. The test itself is a lazy wrapper; testBuildFailure needs the
  # derivation.
  asExpectedFailure =
    r:
    builtins.seq r.reasons (
      pkgs.testers.testBuildFailure
        (r.wrapped.extend {
          modules = [ { globalTimeout = lib.mkForce expectedFailureTimeout; } ];
        }).config.rawTestDerivation
    );
in
{
  # Every case, triaged or not, as the harness runs it, without checking
  # its expectation (for triaging).
  cases = nest (r: r.wrapped) all;
  passing = nest checked passing;
  expectedFailures = nest (r: asExpectedFailure r // { unsupported = r.reasons; }) failing;
  # The ids of the cases expected to pass.
  passingIds = lib.attrNames passing;
  # The ids of the cases not triaged yet.
  untriaged = lib.attrNames (lib.filterAttrs (_: r: r.expected == null) all);
  # Per case, the ids of the adjustments (adjustments.nix) it runs with.
  adjustments = nest (r: r.adjustments) all;
  # Per case and node, what the harness does to it (harness.nix `explain`).
  explain = nest (r: r.explain) all;
  # Every triaged case by id: `expected` ("pass" or "fail"), `reasons` to
  # fail ([ ] when it's expected to pass), and `expectedFailure` its test as
  # in expectedFailures.
  triaged = lib.mapAttrs (_: r: {
    inherit (r) expected reasons;
    expectedFailure = asExpectedFailure r;
  }) triaged;
}
