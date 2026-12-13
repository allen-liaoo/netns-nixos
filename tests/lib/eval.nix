# Builds an evaluation-only check from pieces (tests/<dir>/eval/*.nix). Each
# piece is a file
#   { lib, h }: { module ? { }; badModule ? { }; tests = { cfg, bad }: { … }; }
# Every piece's module is merged into one host (`cfg`), and every badModule
# into a second host for configuration that fails assertions (`bad`), so the
# check is at most two evaluations, however many pieces there are. A host no
# test reads isn't evaluated. A piece owns its namespaces and services, and
# its tests look only at those, so the pieces don't depend on each other.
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

  # Helpers the pieces share.
  h = rec {
    failedAssertions = cfg: map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
    # The failed assertions starting with `prefix`, sorted.
    failedWith =
      prefix: cfg: lib.sort lib.lessThan (lib.filter (lib.hasPrefix prefix) (failedAssertions cfg));
  };

  imported = map (f: import f { inherit lib h; }) pieces;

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

  cfg = evalHost (map (p: p.module or { }) imported);
  bad = evalHost (map (p: p.badModule or { }) imported);

  # Two pieces defining the same test name would silently drop one.
  tests = lib.foldl' (
    acc: t:
    let
      dup = lib.intersectLists (lib.attrNames acc) (lib.attrNames t);
    in
    if dup == [ ] then acc // t else throw "${name} tests defined twice: ${toString dup}"
  ) { } (map (p: p.tests { inherit cfg bad; }) imported);
in
builtins.seq
  (lib.debug.throwTestFailures {
    failures = lib.debug.runTests tests;
    description = "${name} tests";
  })
  (
    pkgs.writeText "${name}-check.json" (
      builtins.toJSON (output {
        inherit cfg bad h;
      })
    )
  )
