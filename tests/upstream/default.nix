# Upstream NixOS VM tests, run with each node's networking inside a network
# namespace (harness.nix).
#
# A case is one pkgs.nixosTests entry. Its id is its attribute path there,
# joined with dots (`networking.scripted.loopback`), and the outputs nest
# cases the same way. The cases are the upstream ones in the coverage
# catalog, ../coverage/tests.json, which maps files.nix to them (see
# ../coverage/tests.nix). A triaged case is expected to pass unless the
# module reports it unsupported, or it's in known-failures.nix.
{
  pkgs,
  lib,
  netnsModule,
}:
let
  inNamespace = import ./harness.nix { inherit pkgs lib netnsModule; };
  knownFailures = import ./known-failures.nix;

  ids = map (c: c.upstreamAttr) (
    lib.filter (c: c.type == "upstream") (lib.attrValues (lib.importJSON ../coverage/tests.json).cases)
  );

  # The cases whose failures have been worked through (the fix ladder in
  # ../../docs/internals.md), by id or id prefix. Only these are sorted into
  # `passing` and `expectedFailures`, so CI runs only these: an untriaged
  # case the module doesn't report unsupported may still fail.
  triaged = [ "networking.scripted" ];
  isTriaged = id: lib.any (p: id == p || lib.hasPrefix "${p}." id) triaged;

  # Seconds. Passing cases take 30-60 s, including boot.
  expectedFailureTimeout = 300;

  all = lib.genAttrs ids (
    id:
    let
      path = lib.splitString "." id;
      r = inNamespace id (lib.getAttrFromPath path pkgs.nixosTests);
    in
    r
    // {
      inherit path;
      unsupported = r.unsupported ++ lib.optional (knownFailures ? ${id}) knownFailures.${id};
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
in
{
  # Every case, triaged or not. Building one of these evaluates only that
  # case; `passing` and `expectedFailures` evaluate every triaged case's
  # `unsupported` to sort them. See ../lib/build-upstream.sh.
  cases = nest (r: r.wrapped) all;
  passing = nest (r: r.wrapped) passing;
  # Built separately, not in CI. They only need to fail, so a hang ends at a
  # short global timeout instead of the driver's (900 s per wait_until_*).
  # A case that passes, slower than that, shows as failing.
  expectedFailures = nest (
    r:
    # The test itself is a lazy wrapper; testBuildFailure needs the derivation.
    pkgs.testers.testBuildFailure
      (r.wrapped.extend {
        modules = [ { globalTimeout = lib.mkForce expectedFailureTimeout; } ];
      }).config.rawTestDerivation
    // {
      inherit (r) unsupported;
    }
  ) failing;
  # The ids of the cases expected to pass, for building them one at a time.
  passingIds = lib.attrNames passing;
  # The ids of the cases not triaged yet.
  untriaged = lib.filter (id: !isTriaged id) ids;
  # Per case, the ids of the adjustments (adjustments.nix) it runs with.
  adjustments = nest (r: r.adjustments) all;
}
