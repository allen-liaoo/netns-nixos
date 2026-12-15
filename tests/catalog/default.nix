# catalog.json (catalog.schema.json), from the upstream scans generate.sh
# wrote to `upstreamDir` (one JSON file per top-level pkgs.nixosTests
# attribute tests/upstream/cases.nix lists, from scan.nix's `upstream`),
# this repo's checks, tests/upstream/cases.nix and
# tests/upstream/adjustments.nix, and each triaged upstream case's reasons
# to fail, which generate.sh wrote to `reasonsDir` (<id>.json, from
# upstreamTests.triaged.<id>.reasons).
#
# { tests; warnings; }: warnings are cases whose scan lost part of a
# configuration (a subtree that throws with the scanner's stub arguments),
# so they may set more options than catalog.json says.
{ upstreamDir, reasonsDir }:
let
  scan = import ./scan.nix { };
  inherit (scan) lib;

  inherit (import ../upstream/adjustments.nix { inherit lib; }) adjustments;
  caseLib = import ../upstream/lib/case.nix { inherit lib; };

  scanned = lib.concatMapAttrs (
    f: _:
    if lib.hasSuffix ".json" f then builtins.fromJSON (builtins.readFile "${upstreamDir}/${f}") else { }
  ) (builtins.readDir upstreamDir);

  # The triaged cases' reasons to fail, by id; an empty list for one expected
  # to pass. Untriaged cases aren't run, so they have no expectation.
  reasons = lib.mapAttrs' (
    f: _: lib.nameValuePair (lib.removeSuffix ".json" f) (lib.importJSON "${reasonsDir}/${f}")
  ) (builtins.readDir reasonsDir);
  expectation =
    r:
    if r == [ ] then
      { expected = "pass"; }
    else
      {
        expected = "fail";
        reasons = r;
      };

  failed = lib.attrNames (lib.filterAttrs (_: c: c ? failed) scanned);
  upstreamCases = lib.filterAttrs (_: c: !(c ? failed)) scanned;

  # cases.nix must have an entry for every case below the attributes it
  # lists, and none for a case that isn't there (resolve fails evaluation
  # otherwise).
  cases = caseLib.resolve (lib.attrNames upstreamCases) (
    import ../upstream/cases.nix { inherit (caseLib) h; }
  );
  triagedWithoutCase = lib.filter (id: !(upstreamCases ? ${id})) (lib.attrNames reasons);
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
      // lib.optionalAttrs (reasons ? ${id}) (expectation reasons.${id})
      // known cases.${id}
    )
  ) upstreamCases;

  # What cases.nix says beyond the expectation, for readers that tell a
  # known failure from one the module reports, and a pass despite warnings
  # from a plain pass.
  known =
    e:
    lib.optionalAttrs (e.expected == "fail" && e.because.kind == "known") {
      knownFailure = { inherit (e.because) checks reason; };
    }
    // lib.optionalAttrs (e.expected == "pass" && e.ignoreWarnings != null) {
      knownPass = {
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
      expected = "pass";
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
  badIds == [ ]
) "upstream case ids the schema doesn't allow: ${toString badIds}";
{
  tests = {
    version = 1;
    adjustments = lib.mapAttrs (_: a: {
      inherit (a) kind;
      description = oneLine a.description;
    }) adjustments;
    cases = upstream // local;
  };
  warnings = lib.mapAttrsToList (
    id: c: "${id}: not scanned (stub arguments threw): ${lib.concatStringsSep ", " c.errors}"
  ) withErrors;
}
