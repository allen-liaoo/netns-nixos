# The documentation site: MkDocs Material over ../docs, with the README as
# its front page (hooks.py), the generated options page (options.nix) and
# the results page (results.py). Built from README.md, docs/ and site/ only,
# plus the modules through the options page and `coverage`.
{
  pkgs,
  # nixpkgs' flake lib, which has nixosSystem.
  lib,
  self,
  # The commit links to the repo point at.
  rev ? self.rev or "main",
  # A coverage.json (scripts/generate-coverage.sh) for the results page, or
  # null for a page that says there's none. scripts/build-site.sh passes one.
  coverage ? null,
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
    ${
      if coverage == null then
        ''
          cat > docs/design/testing/results.md <<'MD'
          # Results

          This build of the site has no coverage data. `nix run .#build-site` builds it with some.
          MD
        ''
      else
        "python3 -I site/results.py ${coverage} > docs/design/testing/results.md"
    }
    NETNS_REPO=$PWD NETNS_REV=${rev} mkdocs build --strict --config-file site/mkdocs.yml --site-dir $out
    runHook postBuild
  '';
  dontInstall = true;
}
