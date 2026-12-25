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
# { id, type, installable, expectation, reasons?, stale }: `installable` is
# what to build, relative to the flake; `expectation` is cases.nix's (works
# for this repo's), with `reasons` when it's expected not to work. That's
# evaluated here, and catalog.json records it too: `stale` if the two differ,
# so catalog.json needs regenerating (nix run .#generate-catalog).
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

  # Whether catalog.json records a different expectation for case `id`.
  stale =
    id: e:
    (catalog.${id}.expectation or null) != e.expectation
    || (catalog.${id}.reasons or [ ]) != (e.reasons or [ ]);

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
        stale = stale "${type}/${check}" { expectation = "works"; };
      };
    };

  upstream =
    id: c:
    let
      t = upstreamTests.triaged.${c.upstreamAttr};
      # Evaluating reasons checks the expectation (upstream/cases.nix).
      e = builtins.seq t.reasons (
        {
          inherit (t) expectation;
          installable = "legacyPackages.${system}.upstreamTests.triaged.\"${c.upstreamAttr}\".test";
        }
        // lib.optionalAttrs (t.reasons != [ ]) { inherit (t) reasons; }
      );
    in
    {
      suite = "upstream";
      set = lib.removeSuffix ".nix" (lib.removePrefix "nixos/tests/" (lib.head c.files));
      case = {
        inherit id;
        inherit (c) type;
        stale = stale id e;
      }
      // e;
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
