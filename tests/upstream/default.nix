# Upstream NixOS VM tests, run with each node's networking inside a network
# namespace (harness.nix).
#
# A case is one pkgs.nixosTests entry. Its id is its attribute path there,
# joined with dots (`networking.scripted.loopback`), and the outputs nest
# cases the same way. A case is expected to pass unless the module reports it
# unsupported, or it's in known-failures.nix.
{
  pkgs,
  lib,
  netnsModule,
}:
let
  inNamespace = import ./harness.nix { inherit pkgs lib netnsModule; };
  knownFailures = import ./known-failures.nix;

  # The pkgs.nixosTests attribute paths to run, each a test or a set of
  # tests.
  selected = [
    [
      "networking"
      "scripted"
    ]
  ];

  # Every test at or below `path`, by id. Tests without nodes have nothing
  # to put in a namespace.
  testsAt =
    path:
    let
      v = lib.getAttrFromPath path pkgs.nixosTests;
    in
    if lib.isDerivation v then
      lib.optionalAttrs (v.config.nodes != { }) {
        ${lib.concatStringsSep "." path} = {
          inherit path;
          test = v;
        };
      }
    else
      lib.concatMapAttrs (n: _: testsAt (path ++ [ n ])) v;

  all = lib.mapAttrs (
    id: c:
    let
      r = inNamespace id c.test;
    in
    r
    // {
      inherit (c) path;
      unsupported = r.unsupported ++ lib.optional (knownFailures ? ${id}) knownFailures.${id};
    }
  ) (lib.mergeAttrsList (map testsAt selected));

  # Nests a set keyed by id by the cases' attribute paths.
  nest =
    f: set:
    lib.foldlAttrs (
      acc: _: r:
      lib.recursiveUpdate acc (lib.setAttrByPath r.path (f r))
    ) { } set;
  passing = lib.filterAttrs (_: r: r.unsupported == [ ]) all;
  failing = lib.filterAttrs (_: r: r.unsupported != [ ]) all;
in
{
  # Every case, whether it's expected to pass or not. Building one of these
  # evaluates only that case; `passing` and `expectedFailures` evaluate every
  # case's `unsupported` to sort them. See ../lib/build-upstream.sh.
  cases = nest (r: r.wrapped) all;
  passing = nest (r: r.wrapped) passing;
  # Built separately: a failing case can wait out the driver's timeouts.
  expectedFailures = nest (
    # The test itself is a lazy wrapper; testBuildFailure needs the derivation.
    r: pkgs.testers.testBuildFailure r.wrapped.config.rawTestDerivation // { inherit (r) unsupported; }
  ) failing;
  # The ids of the cases expected to pass, for building them one at a time.
  passingIds = lib.attrNames passing;
  # Per case, the ids of the adjustments (adjustments.nix) it runs with.
  adjustments = nest (r: r.adjustments) all;
}
