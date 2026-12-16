# This repository's scripts, each packaged with the tools it uses from the
# flake's nixpkgs pin. The flake's apps run them, e.g.
#   nix run .#generate-catalog
# Each works on the git working tree it's run in (git rev-parse
# --show-toplevel), not the flake's copy in the store: the scanner needs the
# working tree's paths (tests/catalog/scan.nix), and results record its
# commit. Nix itself is the host's, which must match its daemon.
{ pkgs }:
let
  inherit (pkgs) lib;

  # <name>.sh, packaged as <name>.
  script =
    name:
    {
      description,
      runtimeInputs,
      bashOptions ? [
        "errexit"
        "nounset"
        "pipefail"
      ],
    }:
    pkgs.writeShellApplication {
      inherit name bashOptions;
      text = builtins.readFile ./${name}.sh;
      runtimeInputs = runtimeInputs ++ [
        pkgs.bash
        pkgs.coreutils
        pkgs.git
      ];
      meta = { inherit description; };
    };
in
lib.fix (self: {
  generate-catalog = script "generate-catalog" {
    description = "Regenerate tests/catalog.json, the test case catalog";
    runtimeInputs = with pkgs; [
      check-jsonschema
      findutils
      gnugrep
      jq
    ];
  };
  generate-coverage = script "generate-coverage" {
    description = "Join tests/catalog.json with suites' results into coverage.json";
    runtimeInputs = with pkgs; [
      check-jsonschema
      jq
    ];
  };
  run-set = script "run-set" {
    description = "Run one set of a test suite and compare it with its expectations";
    runtimeInputs = with pkgs; [
      findutils
      gawk
      gnugrep
      gnused
      jq
      util-linux # flock
    ];
    # It handles failures itself: a case that fails doesn't end the run.
    bashOptions = [
      "nounset"
      "pipefail"
    ];
  };
  merge-results = script "merge-results" {
    description = "Merge results files of one suite into one";
    runtimeInputs = [ pkgs.jq ];
  };
  build-site = script "build-site" {
    description = "Build the documentation site with a results page";
    runtimeInputs = [ self.generate-coverage ];
  };
})
