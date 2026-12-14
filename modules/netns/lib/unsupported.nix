# Configuration that evaluates but can't work inside a namespace, mostly
# because it relies on udev, which never sees interfaces in a namespace, and
# configuration that may not. Each becomes a warning; only the first kind is
# `unsupported`, which the upstream-test harness also reads. Plain functions,
# not a module.
{ lib }:
let
  harvest = import ./harvest.nix { inherit lib; };
in
{
  # The reasons namespace `n` (`ns`) of a host with `hostConfig` can't work
  # as configured.
  unsupportedOf =
    hostConfig: n: ns:
    let
      c = ns.eval.config.networking;
      # Interfaces that something creates inside this namespace.
      createdHere =
        lib.attrNames ns.veths
        ++ lib.concatLists (
          lib.mapAttrsToList (
            _: other: lib.mapAttrsToList (_: v: v.peer.name) (lib.filterAttrs (_: v: v.peer.namespace == n) other.veths)
          ) hostConfig.networking.namespaces
        )
        ++ lib.attrNames (lib.filterAttrs (_: i: i.virtual) c.interfaces)
        ++ lib.concatMap lib.attrNames [
          c.bridges
          c.bonds
          c.vlans
          c.macvlans
          c.ipvlans
          c.sits
          c.ipips
          c.greTunnels
          c.wireguard.interfaces
        ];
      # Interfaces moved in from root.
      movedIn =
        ns.interfaces
        ++ lib.attrNames (
          lib.filterAttrs (_: w: w.interfaceNamespace == n) hostConfig.networking.wireguard.interfaces
        );
      configured = lib.filter (i: i != "lo") (lib.attrNames c.interfaces);
      # Every interface the namespace's config (networking.namespaces.<n>.config)
      # references, along with the options that reference it.
      # Each of these should exist in the namespace. (Upstream adds a
      # networking.interfaces entry for parents and members, but not for a
      # tunnel's `dev`.)
      usedBy =
        let
          # networking.<kind>.<name> names the interfaces `names` returns.
          on =
            kind: names:
            lib.concatLists (
              lib.mapAttrsToList (
                name: v: map (i: { ${i} = "networking.${kind}.${name}"; }) (lib.filter (i: i != null) (names v))
              ) c.${kind}
            );
        in
        lib.zipAttrs (
          map (i: { ${i} = "networking.interfaces.${i}"; }) configured
          ++ on "vlans" (v: [ v.interface ]) # parent
          ++ on "macvlans" (v: [ v.interface ]) # parent
          ++ on "ipvlans" (v: [ v.interface ]) # parent
          ++ on "bridges" (v: v.interfaces) # members
          ++ on "bonds" (v: v.interfaces) # members
          ++ on "sits" (v: [ v.dev ]) # underlying device, if set
          ++ on "ipips" (v: [ v.dev ])
          ++ on "greTunnels" (v: [ v.dev ])
          ++ on "fooOverUDP" (v: [ (v.local.dev or null) ])
        );
      # Applied by udev .link files: on the host, before a NIC is moved, and
      # never to interfaces created inside a namespace.
      udevSettings = i: i.macAddress != null || i.mtu != null || i.wakeOnLan.enable;
      hostIfs = hostConfig.networking.interfaces;
      gaps = harvest.hostGapsOf hostConfig ns;
    in
    map (
      i:
      "${lib.concatStringsSep ", " usedBy.${i}}: ${i} is configured but isn't in the namespace: nothing creates it there or moves it in. If it's a host NIC, list it in networking.namespaces.<n>.interfaces to move it in; otherwise add networking.namespaces.<n>.veths.${i}, or set networking.interfaces.${i}.virtual = true for a tun/tap. (If networking.localCommands creates it, its address setup may still race.)"
    ) (lib.subtractLists (createdHere ++ movedIn ++ [ "lo" ]) (lib.attrNames usedBy))
    ++ map (
      i:
      "networking.interfaces.${i}: macAddress, mtu and wakeOnLan are applied by udev .link files, which never apply to interfaces created inside a namespace."
    ) (lib.filter (i: lib.elem i createdHere && udevSettings c.interfaces.${i}) configured)
    ++ map (
      i:
      "networking.interfaces.${i}: macAddress, mtu and wakeOnLan are applied by udev .link files, which are dropped inside a namespace. Set them in the host's networking.interfaces.${i} instead; root's udev applies them before ${i} is moved."
    ) (
      lib.filter (
        i: c.interfaces ? ${i} && udevSettings c.interfaces.${i} && !(hostIfs ? ${i} && udevSettings hostIfs.${i})
      ) ns.interfaces
    )
    ++ lib.optional (c.wlanInterfaces != { }) "networking.wlanInterfaces are created by udev rules, which never run in a namespace."
    ++ lib.optional (c.hostName != hostConfig.networking.hostName) "networking.hostName is ignored: a network namespace shares the host's hostname (\"${hostConfig.networking.hostName}\")."
    # The hostname is per UTS namespace, so it's the host's. dhcpcd only
    # changes it while it's one of these, checked at run time.
    ++ lib.optional (
      ns.harvested ? dhcpcd
      && c.dhcpcd.setHostname
      && lib.elem hostConfig.networking.hostName [ "" "localhost" "nixos" ]
    ) "networking.dhcpcd.setHostname would let this namespace's DHCP lease set the host's hostname (\"${hostConfig.networking.hostName}\" on the host). Set networking.dhcpcd.setHostname = false here, or give the host a hostname."
    ++ lib.optional (
      c.proxy.envVars != { } && c.proxy.envVars != hostConfig.networking.proxy.envVars
    ) "networking.proxy sets environment variables for login sessions (environment.sessionVariables), which are the host's. Set networking.proxy on the host, or the variables in the services that need them."
    ++ lib.optional (
      c.firewall.enable && c.firewall.backend == "firewalld"
    ) "networking.firewall.backend = \"firewalld\" needs firewalld, a single system-wide daemon with a fixed D-Bus name, configured in the host's /etc/firewalld."
    ++ lib.optional (c.vswitches != { }) "networking.vswitches needs Open vSwitch, a single global daemon."
    # Users and groups exist host-wide, and the namespace's own users.users
    # isn't carried over (lib/harvest.nix, hostGapsOf).
    ++ map (
      u: "A service of this namespace runs as user ${u}, which the host doesn't define. Declare users.users.${u} in the host's configuration."
    ) gaps.users
    ++ map (
      g: "A service of this namespace runs with group ${g}, which the host doesn't define. Declare users.groups.${g} in the host's configuration."
    ) gaps.groups
    ++ map (
      l: "systemd.network.links.${l} is applied by udev, which never sees interfaces inside a namespace."
    ) (harvest.userNetworkEntries ns.eval "links")
    ++ map (
      k: "systemd.network.${k} is read by systemd-networkd, which doesn't run in a namespace."
    ) (
      lib.concatMap (kind: map (e: "${kind}.${e}") (harvest.userNetworkEntries ns.eval kind)) [
        "netdevs"
        "networks"
      ]
    );

  # What may keep namespace `ns` of a host with `hostConfig` from working,
  # but doesn't for certain: host config its networking comes with that the
  # host lacks (lib/harvest.nix, hostGapsOf). Missing users and groups are
  # unsupportedOf's instead.
  advisoriesOf =
    hostConfig: ns:
    let
      gaps = harvest.hostGapsOf hostConfig ns;
    in
    lib.optional (gaps.kernelModules != [ ]) (
      "Uses kernel modules the host doesn't load at boot: "
      + lib.concatStringsSep ", " gaps.kernelModules
      + ". Most load on demand; add any that don't (such as fou, or conntrack helpers) to the host's boot.kernelModules."
    )
    ++ lib.optional (gaps.tools != [ ]) (
      "Its networking comes with tools the host doesn't have: "
      + lib.concatStringsSep ", " gaps.tools
      + ". To run them in the namespace (ip netns exec, services attached with networkNamespace), add them to the host's environment.systemPackages."
    );
}
