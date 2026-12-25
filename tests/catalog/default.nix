# catalog.json (catalog.schema.json), from the upstream scans
# scripts/generate-catalog.sh wrote to `upstreamDir` (one JSON file per
# top-level pkgs.nixosTests attribute tests/suites/upstream/cases.nix lists,
# from scan.nix's `upstream`), this repo's checks,
# tests/suites/upstream/cases.nix and tests/suites/upstream/adjustments.nix,
# and each triaged upstream case's reasons not to work, which it wrote to
# `reasonsDir` (<id>.json, from upstreamTests.triaged.<id>.reasons).
#
# { tests; warnings; }: warnings are cases whose scan lost part of a
# configuration (a subtree that throws with the scanner's stub arguments),
# so they may set more options than catalog.json says.
{ upstreamDir, reasonsDir }:
let
  scan = import ./scan.nix { };
  inherit (scan) lib;

  inherit (import ../suites/upstream/adjustments.nix { inherit lib; }) adjustments;
  caseLib = import ../suites/upstream/lib/case.nix { inherit lib; };

  scanned = lib.concatMapAttrs (
    f: _:
    if lib.hasSuffix ".json" f then builtins.fromJSON (builtins.readFile "${upstreamDir}/${f}") else { }
  ) (builtins.readDir upstreamDir);

  # The triaged cases' reasons not to work, by id; an empty list for one
  # expected to work. Evaluating them checks the cases' expectations.
  reasons = lib.mapAttrs' (
    f: _: lib.nameValuePair (lib.removeSuffix ".json" f) (lib.importJSON "${reasonsDir}/${f}")
  ) (builtins.readDir reasonsDir);

  failed = lib.attrNames (lib.filterAttrs (_: c: c ? failed) scanned);
  upstreamCases = lib.filterAttrs (_: c: !(c ? failed)) scanned;

  # cases.nix must have an entry for every case below the attributes it
  # lists, and none for a case that isn't there (resolve fails evaluation
  # otherwise).
  cases = caseLib.resolve (lib.attrNames upstreamCases) (
    import ../suites/upstream/cases.nix { inherit (caseLib) h; }
  );
  triagedWithoutCase = lib.filter (id: !(upstreamCases ? ${id})) (lib.attrNames reasons);
  # Every triaged case has its reasons evaluated, which checks its expectation.
  triagedWithoutReasons = lib.attrNames (
    lib.filterAttrs (id: e: e.expectation != "untriaged" && !(reasons ? ${id})) cases
  );
  badIds = lib.filter (id: builtins.match "[A-Za-z0-9_.-]+" id == null) (lib.attrNames scanned);

  # Descriptions are wrapped in adjustments.nix; catalog.json has them on one line.
  oneLine =
    s: lib.concatStringsSep " " (lib.filter (l: l != "") (map lib.trim (lib.splitString "\n" s)));

  # A case's attribute path, quoting attribute names where nix needs it.
  attrPath = id: lib.concatMapStringsSep "." lib.strings.escapeNixIdentifier (lib.splitString "." id);

  upstream = lib.mapAttrs' (
    id: c:
    lib.nameValuePair "upstream/${id}" (
      {
        type = "upstream";
        repo = "nixpkgs";
        inherit (c) files;
        upstreamAttr = id;
        attr = "legacyPackages.{system}.upstreamTests.cases.${attrPath id}";
        options = { inherit (c) namespace module; };
        adjustments = lib.sort lib.lessThan (map (a: a.name) cases.${id}.adjust);
      }
      // expectation id cases.${id}
    )
  ) upstreamCases;

  # A case's expectation (cases.nix), with its reasons not to work, the
  # known issue, or the warnings it ignores.
  expectation =
    id: e:
    {
      inherit (e) expectation;
    }
    // lib.optionalAttrs (reasons ? ${id} && reasons.${id} != [ ]) { reasons = reasons.${id}; }
    // lib.optionalAttrs (e.expectation == "known-issue") {
      knownIssue = { inherit (e) checks reason; };
    }
    // lib.optionalAttrs (e.expectation == "works-anyway") {
      ignoreWarnings = {
        inherit (e.ignoreWarnings) checks warnings;
        why = oneLine e.ignoreWarnings.why;
      };
    };

  local = lib.mapAttrs' (
    name: c:
    lib.nameValuePair "${c.type}/${name}" {
      inherit (c) type files;
      repo = "netns-nixos";
      attr = "checks.{system}.${name}";
      options = { inherit (c) namespace module; };
      expectation = "works";
    }
  ) scan.local;

  withErrors = lib.filterAttrs (_: c: c.errors != [ ]) (
    lib.mapAttrs' (id: lib.nameValuePair "upstream/${id}") upstreamCases
    // lib.mapAttrs' (n: c: lib.nameValuePair "${c.type}/${n}" c) scan.local
  );
in
assert lib.assertMsg (failed == [ ]) "upstream cases whose scan failed: ${toString failed}";
assert lib.assertMsg (
  triagedWithoutCase == [ ]
) "triaged upstream cases that aren't in the catalog: ${toString triagedWithoutCase}";
assert lib.assertMsg (
  triagedWithoutReasons == [ ]
) "triaged upstream cases whose reasons weren't evaluated: ${toString triagedWithoutReasons}";
assert lib.assertMsg (
  badIds == [ ]
) "upstream case ids the schema doesn't allow: ${toString badIds}";
{
  tests = {
    version = 1;
    adjustments = lib.mapAttrs (_: a: {
      inherit (a) kind internal;
      description = oneLine a.description;
    }) adjustments;
    cases = upstream // local;
  };
  warnings = lib.mapAttrsToList (
    id: c: "${id}: not scanned (stub arguments threw): ${lib.concatStringsSep ", " c.errors}"
  ) withErrors;
}
