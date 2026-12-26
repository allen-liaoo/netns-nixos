# The test suites, each split into sets of cases, for the runner
# (scripts/run-set.sh) and CI: `<suite>.<set>` is a list of cases.
#
#   suite         set                              cases
#   netns         eval, vm                         this repo's checks
#   netns-extras  eval, vm                         (suites/<suite>)
#   examples      vm
#   upstream      the test file, e.g. nat, or      the triaged upstream cases
#                 networking/networkd-and-scripted (suites/upstream)
#
# Case ids are the coverage data's (catalog.json). This repo's cases
# come from the flake's checks; upstream's from the catalog, which also says
# which test file each is in. Each case is
# { id, type, installable, expectation, check?, catalog }: `installable` is
# what to build, relative to the flake; `expectation` is cases.nix's (works
# for this repo's). An upstream case's `check` is what to evaluate for its
# reasons not to work, which checks its expectation (suites/upstream). It
# isn't evaluated here: an upstream case's evaluation takes gigabytes, and
# the runner evaluates one case at a time. `catalog` is what catalog.json
# records for the case ({ expectation; reasons; }), which the runner compares
# with what it evaluates; if they differ, catalog.json needs regenerating
# (nix run .#generate-catalog).
{
  lib,
  system,
  checks,
  upstreamTests,
}:
let
  catalog = (lib.importJSON ./catalog.json).cases;

  # A check's suite is the longest prefix of its name among the suites of
  # checks (suites/default.nix), so netns-extras-eval is netns-extras', not
  # netns'.
  prefixes = lib.sort (a: b: lib.stringLength a > lib.stringLength b) (
    lib.attrNames (lib.filterAttrs (_: s: s.checks or true) (import ./suites))
  );
  suiteOfCheck =
    check:
    lib.findFirst (p: lib.hasPrefix "${p}-" check) (throw "sets.nix: ${check} matches no suite") prefixes;

  # What catalog.json records for case `id`.
  recorded = id: {
    expectation = catalog.${id}.expectation or null;
    reasons = catalog.${id}.reasons or [ ];
  };

  # A suite's evaluation check is <prefix>-eval; the rest are VM tests (see
  # netns/default.nix).
  local =
    check:
    let
      suite = suiteOfCheck check;
      type = if check == "${suite}-eval" then "eval" else "vm";
    in
    {
      inherit suite;
      set = type;
      case = {
        id = "${type}/${check}";
        inherit type;
        installable = "checks.${system}.${check}";
        expectation = "works";
        catalog = recorded "${type}/${check}";
      };
    };

  upstream =
    id: c:
    let
      t = upstreamTests.triaged.${c.upstreamAttr};
      attr = "legacyPackages.${system}.upstreamTests.triaged.\"${c.upstreamAttr}\"";
    in
    {
      suite = "upstream";
      set = lib.removeSuffix ".nix" (lib.removePrefix "nixos/tests/" (lib.head c.files));
      case = {
        inherit id;
        inherit (c) type;
        inherit (t) expectation;
        installable = "${attr}.test";
        check = "${attr}.reasons";
        catalog = recorded id;
      };
    };

  entries =
    map local (lib.attrNames (removeAttrs checks [ "upstream" ]))
    # Untriaged upstream cases aren't run.
    ++ lib.mapAttrsToList upstream (
      lib.filterAttrs (_: c: c.type == "upstream" && upstreamTests.triaged ? ${c.upstreamAttr}) catalog
    );
in
lib.mapAttrs (
  _: inSuite: lib.mapAttrs (_: map (e: e.case)) (lib.groupBy (e: e.set) inSuite)
) (lib.groupBy (e: e.suite) entries)
