# A namespace's net.* sysctls: those from its nested evaluation's
# boot.kernel.sysctl, plus networking.namespaces.<name>.sysctl.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  units = import ./lib/units.nix { inherit lib; };
  inherit (units) anchor preTarget networkTarget;

  enabled = units.enabledNamespaces config.networking.namespaces;

  sysctlValue =
    v:
    if v == true then
      "1"
    else if v == false then
      "0"
    else
      toString v;

  nsSysctl =
    ns:
    lib.filterAttrs (k: v: lib.hasPrefix "net." k && v != null) ns.eval.config.boot.kernel.sysctl
    // ns.sysctl;

  # net.ipv{4,6}.conf.<if>.* needs the interface; root re-applies these from a
  # udev rule, which never fires inside a namespace.
  isLinkKey =
    k:
    let
      m = builtins.match "net\\.ipv[46]\\.conf\\.([^.]+)\\..*" k;
    in
    m != null && !(lib.elem (lib.head m) [ "all" "default" ]);

  sysctlUnit =
    n: suffix: attrs: extra:
    lib.mkMerge [
      {
        description = "net.* sysctls of netns ${n} (${suffix})";
        bindsTo = [ (anchor n) ];
        after = [ (anchor n) ];
        unitConfig.DefaultDependencies = false;
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          NetworkNamespacePath = units.nsPath n;
          # -e: skip keys that do not exist in a non-init namespace.
          ExecStart = "${pkgs.procps}/bin/sysctl -e -p ${pkgs.writeText "netns-${n}-sysctl-${suffix}.conf" (
            lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${sysctlValue v}\n") attrs)
          )}";
        };
      }
      extra
    ];
in
{
  config = lib.mkIf (enabled != { }) {
    systemd.services = lib.mkMerge (
      lib.mapAttrsToList (n: ns: {
        # Global sysctls, before any interface appears.
        "netns-${n}-sysctl" = sysctlUnit n "global" (lib.filterAttrs (k: _: !isLinkKey k) (nsSysctl ns)) {
          before = [ (preTarget n) ];
          wantedBy = [ (preTarget n) ];
        };
        # Per-interface sysctls, once the interfaces exist.
        "netns-${n}-sysctl-links" = sysctlUnit n "links" (lib.filterAttrs (k: _: isLinkKey k) (nsSysctl ns)) {
          after = [ (preTarget n) ];
          before = [ (networkTarget n) ];
          wantedBy = [ (networkTarget n) ];
        };
      }) enabled
    );
  };
}
