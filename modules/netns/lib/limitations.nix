# Configuration that can't work inside a namespace, and configuration that
# may not. Plain functions, not a module.
#
# - rejectedOf: configuration that picks a networking stack or daemon that
#   doesn't run in a namespace, so the namespace's interfaces or firewall
#   wouldn't be what the configuration says. Each becomes an assertion.
# - unsupportedOf: configuration of which one part is ignored (mostly because
#   it relies on udev, which never sees interfaces in a namespace), while the
#   namespace still does what the rest says. Each becomes a warning, and the
#   upstream-test harness reads them too.
# - advisoriesOf: configuration that may not work. Each becomes a warning.
#
# Their messages are `messages`, which the tests build what they expect
# from. Each is given prefixed with the namespace's config (`inNamespace`),
# which the option paths in it are relative to.
{ lib }:
let
  harvest = import ./harvest.nix { inherit lib; };
  veths = import ./veths.nix { inherit lib; };

  # A message with arguments takes them as an attribute set.
  messages = {
    rejected = {
      useNetworkd = "networking.useNetworkd is true, but systemd-networkd can't run in a namespace: it's a single system-wide daemon. None of the namespace's interfaces would be configured. Set networking.useNetworkd to false in the namespace's config; the host can still use systemd-networkd.";
      wireguardUseNetworkd = "networking.wireguard.useNetworkd is true, but systemd-networkd can't run in a namespace: it's a single system-wide daemon. None of the namespace's WireGuard interfaces would be created. Set networking.wireguard.useNetworkd to false in the namespace's config.";
      firewalldBackend = "networking.firewall.backend is \"firewalld\", but firewalld can't run in a namespace: it's a single system-wide daemon with a fixed D-Bus name, configured in the host's /etc/firewalld. The namespace would have no firewall. Set networking.firewall.backend to \"nftables\" or \"iptables\".";
      vswitches = "networking.vswitches needs Open vSwitch, but Open vSwitch can't run in a namespace: its daemon is a single system-wide one. Run Open vSwitch on the host, and move its ports into the namespace with networking.namespaces.<name>.interfaces.";
      bridgeRstp =
        { bridge }:
        "networking.bridges.${bridge}.rstp is true, but RSTP needs mstpd, which can't run in a namespace: it's a single system-wide daemon with no notion of namespaces. ${bridge} would be tied to the host's mstpd, or fail to come up without one. Set networking.bridges.${bridge}.rstp to false in the namespace's config.";
      networkmanagerEnabled = "networking.networkmanager.enable is true, but NetworkManager can't run in a namespace: it's a single system-wide daemon with a fixed D-Bus name. None of the namespace's interfaces would be configured. Configure them with NixOS's scripted networking options, such as networking.interfaces, in the namespace's config; the host can still use NetworkManager.";
      ifstateEnabled = "networking.ifstate.enable is true, but IfState doesn't run in a namespace: the module doesn't move its service into the namespace. None of the namespace's interfaces would be configured. Configure them with NixOS's scripted networking options, such as networking.interfaces, in the namespace's config.";
      wgQuickInterfaces = "networking.wg-quick.interfaces is set, but wg-quick doesn't run in a namespace: the module doesn't move its services into the namespace, and its dns option would change the host's resolv.conf. None of these WireGuard interfaces would be created. Use networking.wireguard.interfaces in the namespace's config instead.";
      wirelessEnabled = "networking.wireless.enable is true, but wpa_supplicant doesn't run from a namespace's config: it hard-codes paths under /run/wpa_supplicant and has a single D-Bus name. No Wi-Fi interface in the namespace would connect. Instead, move the interface in with networking.namespaces.<name>.interfaces, and in the host's configuration, list it in networking.wireless.interfaces and run its wpa_supplicant in the namespace with systemd.services.wpa_supplicant-<interface>.networkNamespace = \"<name>\".";
      iwdEnabled = "networking.wireless.iwd.enable is true, but iwd can't run in a namespace: it's controlled only over D-Bus, where its name allows a single instance. No Wi-Fi interface in the namespace would connect. Keep networking.wireless.iwd in the host's configuration. To connect a Wi-Fi interface in a namespace, use the host's wpa_supplicant (networking.wireless) instead.";
    };

    unsupported = {
      # `options`: the options that reference `interface`.
      interfaceNotInNamespace =
        { options, interface }:
        "${lib.concatStringsSep ", " options}: ${interface} is configured but isn't in the namespace: nothing creates it there or moves it in. If it's a host NIC, list it in networking.namespaces.<n>.interfaces to move it in; otherwise make it an end of a veth in networking.veths, or set networking.interfaces.${interface}.virtual = true for a tun/tap. (If networking.localCommands creates it, its address setup may still race.)";
      udevSettingsOnCreatedInterface =
        { interface }:
        "networking.interfaces.${interface}: macAddress, mtu and wakeOnLan are applied by udev .link files, which never apply to interfaces created inside a namespace.";
      udevSettingsOnMovedInterface =
        { interface }:
        "networking.interfaces.${interface}: macAddress, mtu and wakeOnLan are applied by udev .link files, which are dropped inside a namespace. Set them in the host's networking.interfaces.${interface} instead; root's udev applies them before ${interface} is moved.";
      wlanInterfaces = "networking.wlanInterfaces are created by udev rules, which never run in a namespace.";
      # `hostName`: the host's.
      hostNameIgnored =
        { hostName }:
        "networking.hostName is ignored: a network namespace shares the host's hostname (\"${hostName}\").";
      # `hostName`: the host's.
      dhcpcdSetsHostname =
        { hostName }:
        "networking.dhcpcd.setHostname would let this namespace's DHCP lease set the host's hostname (\"${hostName}\" on the host). Set networking.dhcpcd.setHostname = false here, or give the host a hostname.";
      proxyEnvVars = "networking.proxy sets environment variables for login sessions (environment.sessionVariables), which are the host's. Set networking.proxy on the host, or the variables in the services that need them.";
      etcHostsEntries = "networking.hosts or networking.extraHosts adds entries to /etc/hosts, which the namespace's services don't read: /etc isn't per network namespace, so they read the host's /etc/hosts. Set the entries in the host's networking.hosts or networking.extraHosts.";
      missingHostUser =
        { user }:
        "A service of this namespace runs as user ${user}, which the host doesn't define. Declare users.users.${user} in the host's configuration.";
      missingHostGroup =
        { group }:
        "A service of this namespace runs with group ${group}, which the host doesn't define. Declare users.groups.${group} in the host's configuration.";
      missingHostKernelModulePackage =
        { package }:
        "The namespace's networking needs the kernel module package ${package}, which the host's boot.extraModulePackages doesn't have. Every namespace runs on the host's kernel, so without the package its modules don't exist, and the interfaces that need them can't be created. Add config.boot.kernelPackages.${package} to the host's boot.extraModulePackages.";
      # `option`: socketNamespace or interfaceNamespace.
      wireguardUndeclaredNamespace =
        {
          interface,
          option,
          namespace,
        }:
        "networking.wireguard.interfaces.${interface}.${option} names the network namespace \"${namespace}\", which networking.namespaces doesn't declare. The module supports only the namespaces it creates. One that the interface's unit creates itself, such as with ip netns add in preSetup, exists only inside the unit, where nothing else can reach it. Declare it with networking.namespaces.${namespace}, or use \"init\" for this namespace.";
      # `option`: the one that puts `interface` in the declared namespace
      # `namespace` (interfaceNamespace, or else socketNamespace), instead of
      # `thisNamespace`, the one whose config defines it.
      wireguardInterfaceElsewhere =
        {
          interface,
          option,
          namespace,
          thisNamespace,
        }:
        "networking.wireguard.interfaces.${interface} ends up in the network namespace \"${namespace}\" (its ${option}), not in this one. The module tracks the interface as this namespace's, so ${namespace}'s units can't follow it, and this namespace's units can't reach it. Declare the interface in networking.namespaces.${namespace}.config instead; its socketNamespace can name this namespace, \"${thisNamespace}\", to keep its UDP socket here.";
      systemdNetworkLink =
        { link }:
        "systemd.network.links.${link} is applied by udev, which never sees interfaces inside a namespace.";
      # `entry`: <kind>.<name>, such as netdevs.50-d0.
      systemdNetworkNetdevOrNetwork =
        { entry }: "systemd.network.${entry} is read by systemd-networkd, which doesn't run in a namespace.";
    };

    advisory = {
      kernelModulesNotLoadedAtBoot =
        { modules }:
        "Uses kernel modules the host doesn't load at boot: "
        + lib.concatStringsSep ", " modules
        + ". Most load on demand; add any that don't (such as fou, or conntrack helpers) to the host's boot.kernelModules.";
      missingHostTools =
        { tools }:
        "Its networking comes with tools the host doesn't have: "
        + lib.concatStringsSep ", " tools
        + ". To run them in the namespace (ip netns exec, services attached with networkNamespace), add them to the host's environment.systemPackages.";
    };
  };
in
{
  inherit messages;

  # Message `m` about namespace `n`'s config, as its warnings and assertions
  # give it.
  inNamespace = n: m: "networking.namespaces.${n}.config: ${m}";

  # The reasons namespace `n` (`ns`) of a host with `hostConfig` can't work
  # as configured.
  unsupportedOf =
    hostConfig: n: ns:
    let
      c = ns.eval.config.networking;
      m = messages.unsupported;
      # Interfaces that something creates inside this namespace.
      createdHere =
        map (e: e.name) (veths.endsIn hostConfig n)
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
      # The values `option` is defined to outside NixOS's own modules and test
      # framework, which add localhost, the hostname and test nodes' names to
      # networking.hosts and networking.extraHosts.
      userDefinitions =
        option:
        map (d: d.value) (
          lib.filter (
            d: builtins.match ".*/nixos/(modules|lib)/.*" (toString d.file) == null
          ) option.definitionsWithLocations
        );
      # Whether the namespace's config adds /etc/hosts entries of its own.
      addsHostsEntries =
        lib.any (hosts: hosts != { }) (userDefinitions ns.eval.options.networking.hosts)
        || lib.any (text: lib.trim text != "") (userDefinitions ns.eval.options.networking.extraHosts);
      # Each WireGuard interface's namespace options, with the namespace each
      # names (null for none).
      wireguardNamespaceRefs = lib.concatLists (
        lib.mapAttrsToList (
          i: w:
          map
            (option: {
              interface = i;
              inherit option;
              target = w.${option};
            })
            [
              "socketNamespace"
              "interfaceNamespace"
            ]
        ) c.wireguard.interfaces
      );
      # Those that name a network namespace the module doesn't declare. "init"
      # already means this namespace (rootNamespaceIs in base.nix).
      undeclaredNamespaceRefs = lib.filter (
        r: r.target != null && !(hostConfig.networking.namespaces ? ${r.target})
      ) wireguardNamespaceRefs;
      # Where each WireGuard interface ends up, as upstream moves it: its
      # interfaceNamespace, or else the socketNamespace it's created in, or
      # else this namespace (target null).
      wireguardDestinations = lib.mapAttrsToList (
        i: w:
        if w.interfaceNamespace != null then
          {
            interface = i;
            option = "interfaceNamespace";
            target = w.interfaceNamespace;
          }
        else
          {
            interface = i;
            option = "socketNamespace";
            target = w.socketNamespace;
          }
      ) c.wireguard.interfaces;
      # Those that end up in another declared namespace.
      interfacesElsewhere = lib.filter (
        d: d.target != null && d.target != n && hostConfig.networking.namespaces ? ${d.target}
      ) wireguardDestinations;
    in
    map (
      i:
      m.interfaceNotInNamespace {
        options = usedBy.${i};
        interface = i;
      }
    ) (lib.subtractLists (createdHere ++ movedIn ++ [ "lo" ]) (lib.attrNames usedBy))
    ++ map (i: m.udevSettingsOnCreatedInterface { interface = i; }) (
      lib.filter (i: lib.elem i createdHere && udevSettings c.interfaces.${i}) configured
    )
    ++ map (i: m.udevSettingsOnMovedInterface { interface = i; }) (
      lib.filter (
        i: c.interfaces ? ${i} && udevSettings c.interfaces.${i} && !(hostIfs ? ${i} && udevSettings hostIfs.${i})
      ) ns.interfaces
    )
    ++ lib.optional (c.wlanInterfaces != { }) m.wlanInterfaces
    ++ lib.optional (c.hostName != hostConfig.networking.hostName) (
      m.hostNameIgnored { inherit (hostConfig.networking) hostName; }
    )
    # The hostname is per UTS namespace, so it's the host's. dhcpcd only
    # changes it while it's one of these, checked at run time.
    ++ lib.optional (
      ns.harvested ? dhcpcd
      && c.dhcpcd.setHostname
      && lib.elem hostConfig.networking.hostName [ "" "localhost" "nixos" ]
    ) (m.dhcpcdSetsHostname { inherit (hostConfig.networking) hostName; })
    ++ lib.optional (
      c.proxy.envVars != { } && c.proxy.envVars != hostConfig.networking.proxy.envVars
    ) m.proxyEnvVars
    ++ lib.optional addsHostsEntries m.etcHostsEntries
    # Users and groups exist host-wide, and the namespace's own users.users
    # isn't carried over (lib/harvest.nix, hostGapsOf).
    ++ map (user: m.missingHostUser { inherit user; }) gaps.users
    ++ map (group: m.missingHostGroup { inherit group; }) gaps.groups
    ++ map (package: m.missingHostKernelModulePackage { inherit package; }) gaps.kernelModulePackages
    # A namespace created by a harvested unit (ip netns add in preSetup) is
    # mounted on /run/netns/<name> only in the unit's own mount namespace,
    # which BindPaths= gives it.
    ++ map (
      r:
      m.wireguardUndeclaredNamespace {
        inherit (r) interface option;
        namespace = r.target;
      }
    ) undeclaredNamespaceRefs
    ++ map (
      d:
      m.wireguardInterfaceElsewhere {
        inherit (d) interface option;
        namespace = d.target;
        thisNamespace = n;
      }
    ) interfacesElsewhere
    ++ map (link: m.systemdNetworkLink { inherit link; }) (harvest.userNetworkEntries ns.eval "links")
    ++ map (entry: m.systemdNetworkNetdevOrNetwork { inherit entry; }) (
      lib.concatMap (kind: map (e: "${kind}.${e}") (harvest.userNetworkEntries ns.eval kind)) [
        "netdevs"
        "networks"
      ]
    );

  # Why namespace `ns`'s configuration is refused (see the top of this file).
  rejectedOf =
    ns:
    let
      c = ns.eval.config.networking;
      m = messages.rejected;
    in
    # The networkd backend generates no services to harvest, only config for
    # a systemd-networkd that can't run in the namespace.
    lib.optional c.useNetworkd m.useNetworkd
    ++ lib.optional (c.wireguard.enable && c.wireguard.useNetworkd && !c.useNetworkd) m.wireguardUseNetworkd
    ++ lib.optional (c.firewall.enable && c.firewall.backend == "firewalld") m.firewalldBackend
    ++ lib.optional (c.vswitches != { }) m.vswitches
    # A bridge with RSTP binds to mstpd.service, which isn't harvested, so it
    # would bind to the host's mstpd.
    ++ map (bridge: m.bridgeRstp { inherit bridge; }) (
      lib.attrNames (lib.filterAttrs (_: bridge: bridge.rstp) c.bridges)
    )
    ++ lib.optional c.networkmanager.enable m.networkmanagerEnabled
    ++ lib.optional c.ifstate.enable m.ifstateEnabled
    ++ lib.optional (c.wg-quick.interfaces != { }) m.wgQuickInterfaces
    ++ lib.optional c.wireless.enable m.wirelessEnabled
    ++ lib.optional c.wireless.iwd.enable m.iwdEnabled;

  # What may keep namespace `ns` of a host with `hostConfig` from working,
  # but doesn't for certain: host config its networking comes with that the
  # host lacks (lib/harvest.nix, hostGapsOf). Missing users and groups are
  # unsupportedOf's instead.
  advisoriesOf =
    hostConfig: ns:
    let
      gaps = harvest.hostGapsOf hostConfig ns;
      m = messages.advisory;
    in
    lib.optional (gaps.kernelModules != [ ]) (m.kernelModulesNotLoadedAtBoot { modules = gaps.kernelModules; })
    ++ lib.optional (gaps.tools != [ ]) (m.missingHostTools { inherit (gaps) tools; });
}
