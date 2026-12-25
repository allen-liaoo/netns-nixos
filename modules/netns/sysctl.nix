# A namespace's net.* sysctls (networking.namespaces.<name>.appliedSysctl),
# applied with systemd-sysctl the way the host applies its own: every key
# when the namespace is created (systemd-sysctl.service on the host), and an
# interface's keys whenever the interface is created (a udev rule on the
# host, which never fires inside a namespace).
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
  sysctlKeys = import ./lib/sysctl.nix { inherit lib; };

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

  # Input: namespace `n` and its options `ns`. Output: a sysctl.d(5) file
  # with its applied sysctls.
  sysctlFile =
    n: ns:
    pkgs.writeText "netns-${n}-sysctl.conf" (
      lib.concatStrings (lib.mapAttrsToList (k: v: "${k}=${sysctlValue v}\n") ns.appliedSysctl)
    );

  # Input: namespace `n` and its options `ns`. Output: the interfaces that get
  # a unit applying their keys, as a list of names.
  interfacesWithKeys =
    n: ns:
    let
      # The interfaces the keys are for, globs included.
      keyInterfaces = lib.pipe ns.appliedSysctl [
        lib.attrNames
        (map sysctlKeys.interfaceOf)
        (lib.filter (i: i != null))
        lib.unique
      ];
      # Interfaces named by a key.
      named = lib.filter (i: !sysctlKeys.isGlob i) keyInterfaces;
      # Interfaces created by a known unit: a creator unit, or the
      # <if>-netdev unit NixOS creates it with (as in followInterface).
      created =
        lib.attrNames nsUnits.${n}.creatorsByInterface
        ++ lib.pipe ns.harvested [
          lib.attrNames
          (lib.filter (lib.hasSuffix "-netdev"))
          (map (lib.removeSuffix "-netdev"))
        ];
      # A glob may match any created interface. Whether it does is left to
      # systemd-sysctl, as on the host.
      hasGlob = lib.any sysctlKeys.isGlob keyInterfaces;
    in
    lib.unique (named ++ lib.optionals hasGlob created);

  # Input: namespace `n`, its options `ns`, and an interface `i` in it.
  # Output: dependency lists that make a unit built on `i` follow it, the
  # way harvested units follow their interfaces (lib/unit/rebuilding.nix,
  # harvestedServices).
  followInterface =
    n: ns: i:
    let
      creator = nsUnits.${n}.creatorsByInterface.${i} or null;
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

  # Input: namespace `n`, its options `ns`, the unit's name suffix, the
  # systemd-sysctl options, and more unit definitions. Output: a unit that
  # runs systemd-sysctl with the namespace's sysctl file inside it.
  sysctlUnit =
    n: ns: suffix: options: extra:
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
          ExecStart = utils.escapeSystemdExecArgs (
            [ "${config.systemd.package}/lib/systemd/systemd-sysctl" ] ++ options ++ [ (sysctlFile n ns) ]
          );
        };
      }
      extra
    ];

  # Input: namespace `n` and its options `ns`. Output: the keys of its
  # `sysctl` option that aren't net.* sysctls.
  nonNetKeys = ns: lib.filter (key: !sysctlKeys.isNetKey key) (lib.attrNames ns.sysctl);
in
{
  config = lib.mkIf (enabled != { }) {
    assertions = lib.mapAttrsToList (n: ns: {
      assertion = nonNetKeys ns == [ ];
      message = "networking.namespaces.${n}.sysctl sets ${lib.concatStringsSep ", " (nonNetKeys ns)}, but only net.* sysctls belong to a network namespace. Any other sysctl is shared by the whole host, so setting it inside the namespace would change it for the host too. To set it for the host, use boot.kernel.sysctl.";
    }) enabled;

    systemd.services = lib.mkMerge (
      lib.mapAttrsToList (
        n: ns:
        {
          # Every key, before any unit creates an interface, so each created
          # interface starts from `default`'s values (writing `all` changes
          # only the interfaces that exist), as on the host. Harvested units
          # are after the pre target; the creator units are ordered here.
          "netns-${n}-sysctl" = sysctlUnit n ns "global" [ ] {
            before = [ (preTarget n) ] ++ lib.unique (lib.attrValues nsUnits.${n}.creatorsByInterface);
            wantedBy = [ (preTarget n) ];
          };
        }
        # Each interface's keys, whenever the interface is created.
        // lib.listToAttrs (
          map (
            i:
            lib.nameValuePair "netns-${n}-sysctl-${i}" (
              sysctlUnit n ns i (map (prefix: "--prefix=${prefix}") (sysctlKeys.interfacePrefixes i)) (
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
          ) (interfacesWithKeys n ns)
        )
      ) enabled
    );
  };
}
