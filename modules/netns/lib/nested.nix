# The nested NixOS evaluation of a namespace's `config`, the same mechanism
# as containers.<name>.config. Plain functions, not a module.
{ lib }:
let
  nestedBase = import ./base.nix { inherit lib; };
in
{
  # The nested evaluation of namespace `n` with modules `defs`, for a host
  # with `hostConfig`, `pkgs` and `modulesPath`.
  evalNs =
    {
      hostConfig,
      pkgs,
      modulesPath,
    }:
    n: defs:
    import "${modulesPath}/../lib/eval-config.nix" {
      system = null;
      prefix = [
        "networking"
        "namespaces"
        n
        "config"
      ];
      modules = [
        nestedBase.required
        (nestedBase.rootNamespaceIs n)
        nestedBase.defaults
        {
          # Share the host's package set: no second nixpkgs evaluation, and
          # harvested units reference the same store paths as the host.
          nixpkgs.pkgs = pkgs;
          # Only dhcpcd differs (see dhcpcdWithoutUdev). Modules get
          # nixpkgs.pkgs through `appendOverlays`, which returns the original
          # package set, so the change goes on the `pkgs` module argument
          # itself; the nixpkgs module sets that at default priority.
          _module.args.pkgs = lib.mkForce (nestedBase.dhcpcdWithoutUdev pkgs); # prefer override because overlay is innefficient
          system.stateVersion = hostConfig.system.stateVersion;
          # Every namespace runs on the host's kernel, so upstream's modules
          # pick kernel module packages (boot.extraModulePackages) for it.
          boot.kernelPackages = lib.mkForce hostConfig.boot.kernelPackages;
          networking.hostName = lib.mkDefault hostConfig.networking.hostName;
        }
      ]
      ++ defs;
    };
}
