# coverage.json (../schemas/coverage.schema.json): ../catalog.json joined
# with one run's results (../schemas/results.schema.json), indexed by option.
# Called by generate.sh.
#
# { coverage; warnings; }: warnings are options a case sets that aren't in
# their scope's index (internal or invisible ones), which coverage.json
# leaves out.
{ results }:
let
  scan = import ../catalog/scan.nix { };
  inherit (scan) lib scopeOptions;

  catalog = lib.importJSON ../catalog.json;
  run = lib.importJSON results;

  # A case that isn't in the results (untriaged, or its suite didn't run)
  # has no outcome.
  cases = lib.mapAttrs (
    id: c: removeAttrs c [ "attr" "options" ] // (run.cases.${id} or { })
  ) catalog.cases;
  unknown = lib.filter (id: !(catalog.cases ? ${id})) (lib.attrNames run.cases);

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
        name: ids: "${scope} option ${name}, set by ${lib.concatStringsSep ", " ids}, isn't in the index (internal or invisible)"
      ) (removeAttrs set (lib.attrNames scopeOptions.${scope}));
    };
  scopes = lib.genAttrs [ "namespace" "module" ] index;
in
assert lib.assertMsg (
  unknown == [ ]
) "results for cases catalog.json doesn't have (regenerate it?): ${toString unknown}";
{
  coverage = {
    version = 1;
    inherit (run) revisions system;
    inherit (catalog) adjustments;
    inherit cases;
    options = lib.mapAttrs (_: s: s.options) scopes;
  };
  warnings = lib.concatMap (s: s.outside) (lib.attrValues scopes);
}
