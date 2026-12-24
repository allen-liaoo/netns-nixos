# A namespace's net.* sysctls: those from its nested evaluation's
# boot.kernel.sysctl, plus networking.namespaces.<name>.sysctl.
{
  config,
  lib,
  pkgs,
  utils,
  ...
}:
let
  namespaces = import ./lib/namespaces.nix { inherit lib; };
  inherit (namespaces) anchor preTarget networkTarget;
  inherit (import ./lib/systemd.nix { inherit lib; }) netDevice;

  enabled = namespaces.enabledNamespaces config.networking.namespaces;

  unitsLib = import ./lib/unit { inherit lib; };
  nsUnits = lib.mapAttrs (
    n: _:
    unitsLib {
      hostConfig = config;
      nsName = n;
    }
  ) enabled;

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

  # Sysctl key -> the interface it's for, or null for a key that isn't
  # per-interface. net.ipv{4,6}.conf.<if>.* needs the interface; root
  # re-applies these from a udev rule, which never fires inside a namespace.
  # sysctl writes "." in an interface name as "/" (eth0.7: conf.eth0/7).
  linkInterface =
    k:
    let
      m = builtins.match "net\\.ipv[46]\\.conf\\.([^.]+)\\..*" k;
    in
    if m == null || lib.elem (lib.head m) [ "all" "default" ] then
      null
    else
      lib.replaceStrings [ "/" ] [ "." ] (lib.head m);

  # Input: a namespace's options. Output: its per-interface keys, by
  # interface, as { "<if>" = { "<key>" = <value>; }; }.
  linkKeysByInterface =
    ns:
    lib.pipe (nsSysctl ns) [
      (lib.filterAttrs (k: _: linkInterface k != null))
      (lib.mapAttrsToList (k: v: { ${linkInterface k}.${k} = v; }))
      (lib.foldl' lib.recursiveUpdate { })
    ];

  # Input: namespace `n`, its options `ns`, and an interface `i` in it.
  # Output: dependency lists that make a unit built on `i` follow it, the
  # way harvested units follow their interfaces (lib/unit/rebuilding.nix,
  # harvestedServices).
  followInterface =
    n: ns: i:
    let
      creator = (nsUnits.${n}.interfaceCreators utils).${netDevice utils i} or null;
      netdev = "${i}-netdev";
    in
    if creator != null then
      # i has a creator unit: as the device rule.
      {
        wantedBy = [ creator ];
        partOf = [ creator ];
        requisite = [ (preTarget n) ];
        after = [
          creator
          (preTarget n)
        ];
        # Skipped, not failed, while the creator unit is down (creatorDir in
        # lib/namespaces.nix).
        unitConfig.ConditionPathExists = "/run/${namespaces.creatorDir creator}";
      }
    else if ns.harvested ? ${netdev} then
      # NixOS creates i, with the unit upstream names <if>-netdev: as a unit
      # bound to a harvested unit.
      let
        u = nsUnits.${n}.mapUnitName "${netdev}.service";
      in
      {
        bindsTo = [ u ];
        after = [ u ];
        wantedBy = [ u ];
      }
    else
      # Nothing known creates i (local commands): applied once.
      { };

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
          NetworkNamespacePath = namespaces.nsPath n;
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
      lib.mapAttrsToList (
        n: ns:
        {
          # Global sysctls, before any interface appears.
          "netns-${n}-sysctl" =
            sysctlUnit n "global" (lib.filterAttrs (k: _: linkInterface k == null) (nsSysctl ns))
              {
                before = [ (preTarget n) ];
                wantedBy = [ (preTarget n) ];
              };
        }
        # Each interface's sysctls, whenever the interface is created.
        // lib.mapAttrs' (
          i: keys:
          lib.nameValuePair "netns-${n}-sysctl-${i}" (
            sysctlUnit n i keys (
              lib.mkMerge [
                {
                  after = [ (preTarget n) ];
                  before = [ (networkTarget n) ];
                  wantedBy = [ (networkTarget n) ];
                }
                (followInterface n ns i)
              ]
            )
          )
        ) (linkKeysByInterface ns)
      ) enabled
    );
  };
}
