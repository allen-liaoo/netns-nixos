# The test suites, each split into sets of cases, for the runner
# (lib/run-set.sh) and CI: `<suite>.<set>` is a list of cases.
#
#   suite         set                              cases
#   netns         eval, vm                         this repo's checks of
#   netns-extras  eval, vm                         that module (suites.nix)
#   upstream      the test file, e.g. nat, or      the triaged upstream cases
#                 networking/networkd-and-scripted (upstream/default.nix)
#
# Case ids are the coverage data's (catalog.json). This repo's cases
# come from the flake's checks; upstream's from the catalog, which also says
# which test file each is in. Each case is
# { id, type, installable, expected, reasons?, stale }: `installable` is what
# to build, relative to the flake; `expected` is "fail", with `reasons`, when
# the module or harness says it can't work. That's evaluated here, and
# catalog.json records it too: `stale` if the two differ, so catalog.json needs
# regenerating (catalog/generate.sh).
{
  lib,
  system,
  checks,
  upstreamTests,
}:
let
  catalog = (lib.importJSON ./catalog.json).cases;

  # A check's suite is the longest prefix of its name in suites.nix, so
  # netns-extras-eval is netns-extras', not netns'.
  prefixes = lib.sort (a: b: lib.stringLength a > lib.stringLength b) (
    lib.attrNames (import ./suites.nix)
  );
  suiteOfCheck =
    check:
    lib.findFirst (p: lib.hasPrefix "${p}-" check) (throw "sets.nix: ${check} matches no suite") prefixes;

  installable = c: lib.replaceStrings [ "{system}" ] [ system ] c.attr;

  # Whether catalog.json records a different expectation for case `id`.
  stale =
    id: e:
    (catalog.${id}.expected or null) != e.expected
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
        expected = "pass";
        stale = stale "${type}/${check}" { expected = "pass"; };
      };
    };

  upstream =
    id: c:
    let
      t = upstreamTests.triaged.${c.upstreamAttr};
      # Evaluating reasons checks the expectation (upstream/cases.nix).
      e =
        if t.expected == "pass" then
          builtins.seq t.reasons {
            installable = installable c;
            expected = "pass";
          }
        else
          {
            installable = "legacyPackages.${system}.upstreamTests.triaged.\"${c.upstreamAttr}\".expectedFailure";
            expected = "fail";
            inherit (t) reasons;
          };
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
