# coverage.json (../schemas/coverage.schema.json): ../catalog.json joined
# with each suite's latest results (../schemas/results.schema.json),
# indexed by option. Called by scripts/generate-coverage.sh.
#
#   results    paths of results files, at most one per suite; each may come
#              from a different commit
#   revisions  the commits of this catalog.json
#   system     the system the results must be for
#
# { coverage; warnings; }: warnings are options a case sets that aren't in
# their scope's index (internal or invisible ones), which coverage.json
# leaves out.
{
  results,
  revisions,
  system,
}:
let
  scan = import ../catalog/scan.nix { };
  inherit (scan) lib scopeOptions;

  catalog = lib.importJSON ../catalog.json;
  runs = map lib.importJSON results;

  suiteNames = map (r: r.suite) runs;
  repeated = lib.filter (s: lib.count (x: x == s) suiteNames > 1) (lib.unique suiteNames);
  otherSystems = lib.filter (r: r.system != system) runs;

  # { <case id> = { suite; outcome; attempts; ... }; }
  outcomes = lib.mergeAttrsList (
    map (r: lib.mapAttrs (_: res: res // { inherit (r) suite; }) r.cases) runs
  );
  unknown = lib.filter (id: !(catalog.cases ? ${id})) (lib.attrNames outcomes);

  # A case no suite has results for (untriaged, or its suite never ran) has
  # no outcome.
  cases = lib.mapAttrs (
    id: c: removeAttrs c [ "attr" "options" ] // (outcomes.${id} or { })
  ) catalog.cases;

  # { <option> = [ <case id> ]; } for one scope.
  setBy =
    scope:
    lib.mapAttrs (_: lib.sort lib.lessThan) (
      lib.zipAttrs (
        lib.concatLists (
          lib.mapAttrsToList (id: c: map (o: { ${o} = id; }) (c.options.${scope} or [ ])) catalog.cases
        )
      )
    );

  index =
    scope:
    let
      set = setBy scope;
    in
    {
      options = lib.mapAttrs (name: o: o // { cases = set.${name} or [ ]; }) scopeOptions.${scope};
      outside = lib.mapAttrsToList (
        name: ids:
        "${scope} option ${name}, set by ${lib.concatStringsSep ", " ids}, isn't in the index (internal or invisible)"
      ) (removeAttrs set (lib.attrNames scopeOptions.${scope}));
    };
  scopes = lib.genAttrs [ "namespace" "module" ] index;
in
assert lib.assertMsg (repeated == [ ]) "more than one results file for suites: ${toString repeated}";
assert lib.assertMsg (
  otherSystems == [ ]
) "results for another system than ${system}: ${toString (map (r: r.suite) otherSystems)}";
assert lib.assertMsg (
  unknown == [ ]
) "results for cases catalog.json doesn't have (regenerate it?): ${toString unknown}";
{
  coverage = {
    version = 1;
    inherit revisions system cases;
    suites = lib.listToAttrs (
      map (r: lib.nameValuePair r.suite ({ inherit (r) revisions; } // lib.optionalAttrs (r ? finished) { inherit (r) finished; })) runs
    );
    inherit (catalog) adjustments;
    options = lib.mapAttrs (_: s: s.options) scopes;
  };
  warnings = lib.concatMap (s: s.outside) (lib.attrValues scopes);
}
