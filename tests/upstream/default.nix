# Upstream NixOS VM tests, run with each node's networking inside a network
# namespace (harness.nix).
#
# A case is one pkgs.nixosTests entry. Its id is its attribute path there,
# joined with dots (`networking.scripted.loopback`), and the outputs nest
# cases the same way. The cases are the upstream ones in the coverage
# catalog, ../coverage/tests.json, which maps files.nix to them (see
# ../coverage/tests.nix). A triaged case is expected to pass unless the
# module warns about its configuration (`unsupported`), or it's in
# known-failures.nix. Warnings known-passes.nix lists for the case don't
# count: they're about configuration the test doesn't check.
{
  pkgs,
  lib,
  netnsModule,
}:
let
  inNamespace = import ./harness.nix { inherit pkgs lib netnsModule; };
  knownFailures = import ./known-failures.nix;
  knownPasses = import ./known-passes.nix;

  ids = map (c: c.upstreamAttr) (
    lib.filter (c: c.type == "upstream") (lib.attrValues (lib.importJSON ../coverage/tests.json).cases)
  );

  # The cases whose failures have been worked through (the fix ladder in
  # ../../docs/internals.md), by id or id prefix. Only these are sorted into
  # `passing` and `expectedFailures`, so CI runs only these: an untriaged
  # case the module doesn't report unsupported may still fail.
  triaged = [
    "firewall"
    "firewall-firewalld"
    "firewall-nftables"
    "hostname"
    "ipv6"
    "nat"
    "networking.scripted"
    "networkingProxy"
  ];
  isTriaged = id: lib.any (p: id == p || lib.hasPrefix "${p}." id) triaged;

  # Seconds. Passing cases take 30-60 s, including boot.
  expectedFailureTimeout = 300;

  all = lib.genAttrs ids (
    id:
    let
      path = lib.splitString "." id;
      r = inNamespace id (lib.getAttrFromPath path pkgs.nixosTests);
      ignored = (knownPasses.${id} or { ignoredWarnings = [ ]; }).ignoredWarnings;
      isIgnored = w: lib.any (p: lib.hasPrefix p w) ignored;
      stale = lib.filter (p: !lib.any (lib.hasPrefix p) r.unsupported) ignored;
    in
    r
    // {
      inherit path;
      unsupported =
        lib.throwIf (stale != [ ])
          "known-passes.nix: ${id} no longer gets these ignoredWarnings; remove them: ${lib.concatStringsSep "; " stale}"
          (
            lib.filter (w: !isIgnored w) r.unsupported
            ++ lib.optional (knownFailures ? ${id}) knownFailures.${id}.reason
          );
    }
  );

  # Nests a set keyed by id by the cases' attribute paths.
  nest =
    f: set:
    lib.foldlAttrs (
      acc: _: r:
      lib.recursiveUpdate acc (lib.setAttrByPath r.path (f r))
    ) { } set;
  sorted = lib.filterAttrs (id: _: isTriaged id) all;
  passing = lib.filterAttrs (_: r: r.unsupported == [ ]) sorted;
  failing = lib.filterAttrs (_: r: r.unsupported != [ ]) sorted;

  # A case's test, built to succeed only if the test fails. It only needs to
  # fail, so a hang ends at a short global timeout instead of the driver's
  # (900 s per wait_until_*). A case that passes, slower than that, shows as
  # failing. The test itself is a lazy wrapper; testBuildFailure needs the
  # derivation.
  asExpectedFailure =
    r:
    pkgs.testers.testBuildFailure
      (r.wrapped.extend {
        modules = [ { globalTimeout = lib.mkForce expectedFailureTimeout; } ];
      }).config.rawTestDerivation;
in
{
  # Every case, triaged or not. Building one of these evaluates only that
  # case; `passing` and `expectedFailures` evaluate every triaged case's
  # `unsupported` to sort them. The runner uses `triaged` instead (../sets.nix).
  cases = nest (r: r.wrapped) all;
  passing = nest (r: r.wrapped) passing;
  expectedFailures = nest (r: asExpectedFailure r // { inherit (r) unsupported; }) failing;
  # The ids of the cases expected to pass.
  passingIds = lib.attrNames passing;
  # The ids of the cases not triaged yet.
  untriaged = lib.filter (id: !isTriaged id) ids;
  # Per case, the ids of the adjustments (adjustments.nix) it runs with.
  adjustments = nest (r: r.adjustments) all;
  # Every triaged case by id, each on its own, without sorting the others:
  # `reasons` is its `unsupported` ([ ] when it's expected to pass), and
  # `expectedFailure` its test as in expectedFailures.
  triaged = lib.mapAttrs (_: r: {
    reasons = r.unsupported;
    expectedFailure = asExpectedFailure r;
  }) sorted;
}
