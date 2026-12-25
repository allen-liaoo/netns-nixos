# Builds an evaluation-only check from pieces, the files of a suite's eval/.
# Each piece is a file `{ lib, h }: [ group … ]` (or a single group), and a
# group is a fixture with the tests that read it:
#   { module ? { }; badModule ? { }; tests = { cfg, bad }: { … }; }
# Every group's module is merged into one host (`cfg`), and every badModule
# into a second host for configuration that fails assertions (`bad`), so the
# check is at most two evaluations, however many groups there are. A host no
# test reads isn't evaluated. A group owns its namespaces and services, and
# its tests look only at those, so the groups don't depend on each other.
# Merging them also checks that many namespaces coexist on one host.
#
# The tests use nixpkgs' lib.debug.runTests: each is `{ expr; expected; }`,
# with a comment saying why it's there. A failure prints every failed test
# with its expected and actual value, not only the first.
#
# The check builds only a small JSON file of `output { cfg, bad, h }`, which can
# force evaluation of what no test reads, without building it.
{
  nixpkgs,
  system,
  module,
}:
{
  name,
  pieces,
  output,
}:
let
  inherit (nixpkgs) lib;
  pkgs = nixpkgs.legacyPackages.${system};

  # Helpers the groups share.
  h = rec {
    inherit pkgs;
    failedAssertions = cfg: map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
    # The failed assertions starting with `prefix`, sorted.
    failedWith =
      prefix: cfg: lib.sort lib.lessThan (lib.filter (lib.hasPrefix prefix) (failedAssertions cfg));
    # The unit names in directive `key` (After, BindsTo, ...) of a host
    # unit's merged definition, sorted. Harvested units carry upstream's
    # dependencies in unitConfig, and NixOS writes the dependency options
    # into the same key, so this is the whole directive systemd reads.
    directive =
      unit: key:
      lib.sort lib.lessThan (
        lib.concatMap (s: lib.filter (w: w != "") (lib.splitString " " s)) (
          lib.toList (unit.unitConfig.${key} or [ ])
        )
      );
    # The creator units whose runtime directories (creatorDir in
    # lib/namespaces.nix) a unit's ConditionPathExists= checks, sorted.
    # Other paths it checks aren't listed.
    creatorChecks =
      unit:
      let
        prefix = "/run/nixos/netns-creators/";
        paths = lib.toList (unit.unitConfig.ConditionPathExists or [ ]);
      in
      lib.sort lib.lessThan (map (lib.removePrefix prefix) (lib.filter (lib.hasPrefix prefix) paths));
  };

  # Every piece's groups, in order
  groups = lib.concatMap (f: lib.toList (import f { inherit lib h; })) pieces;

  evalHost =
    modules:
    (nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        module
        # What any NixOS system needs to evaluate.
        {
          system.stateVersion = "26.11";
          boot.loader.grub.enable = false;
          fileSystems."/" = {
            device = "/dev/null";
            fsType = "ext4";
          };
        }
      ]
      ++ modules;
    }).config;

  cfg = evalHost (map (g: g.module or { }) groups);
  bad = evalHost (map (g: g.badModule or { }) groups);

  # Two groups defining the same test name would silently drop one.
  tests = lib.foldl' (
    acc: t:
    let
      dup = lib.intersectLists (lib.attrNames acc) (lib.attrNames t);
    in
    if dup == [ ] then acc // t else throw "${name} tests defined twice: ${toString dup}"
  ) { } (map (g: g.tests { inherit cfg bad; }) groups);
  failures = lib.debug.runTests tests;
in
# The failures are checked in the file's text, which only building reads,
# so `steps` can be read even when tests fail. Evaluating the check (its
# drvPath) still fails. (writeText would read the text right away.)
pkgs.runCommand "${name}-check.json"
  {
    text = builtins.seq (lib.debug.throwTestFailures {
      inherit failures;
      description = "${name} tests";
    }) (builtins.toJSON (output { inherit cfg bad h; }));
    passAsFile = [ "text" ];
  }
  ''
    cp "$textPath" "$out"
  ''
// {
  # Each test and whether it passed, for the runner (run-set.sh), which
  # reports them like a VM test's subtests.
  steps =
    let
      failed = map (f: f.name) failures;
    in
    map (t: {
      name = t;
      passed = !lib.elem t failed;
    }) (lib.attrNames tests);
}
