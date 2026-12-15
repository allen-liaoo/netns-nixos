# The documentation site: MkDocs Material over ../docs, with the README as
# its front page (hooks.py) and the generated options page (options.nix).
# Built from README.md, docs/ and site/ only, plus the modules through the
# options page.
{
  pkgs,
  # nixpkgs' flake lib, which has nixosSystem.
  lib,
  self,
  # The commit links to the repo point at.
  rev ? self.rev or "main",
}:
let
  python = pkgs.python3.withPackages (ps: [
    ps.mkdocs-material
    ps.pymdown-extensions
  ]);
  options = import ./options.nix {
    inherit
      pkgs
      lib
      self
      rev
      ;
  };
in
pkgs.stdenvNoCC.mkDerivation {
  name = "netns-nixos-site";
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../README.md
      ../docs
      ./.
    ];
  };
  nativeBuildInputs = [ python ];
  buildPhase = ''
    runHook preBuild
    mkdir -p docs/reference
    cp ${options} docs/reference/options.md
    NETNS_REPO=$PWD NETNS_REV=${rev} mkdocs build --strict --config-file site/mkdocs.yml --site-dir $out
    runHook postBuild
  '';
  dontInstall = true;
}
