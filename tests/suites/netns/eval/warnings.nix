# Warnings for configuration with no effect, or a surprising one.
{ lib, h }:
let
  # The namespaces whose config got a warning starting with `prefix`, among
  # host `cfg`'s warnings.
  warnedNamespaces =
    cfg: prefix:
    lib.unique (
      lib.concatMap (
        w:
        let
          m = builtins.match "networking\\.namespaces\\.([^.]+)\\.config: (.*)" w;
        in
        lib.optional (m != null && lib.hasPrefix prefix (lib.elemAt m 1)) (lib.head m)
      ) cfg.warnings
    );
in
[
  # req: needs host config the host lacks: a user and groups to run a service
  # as, kernel modules (fou, wireguard) and tools (wireguard-tools).
  {
    module = {
      networking.namespaces.req = {
        extraHarvest = [ "req-.*" ];
        config = {
          systemd.services.req-daemon = {
            script = "true";
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              User = "netns-req";
              Group = "netns-req";
              SupplementaryGroups = [ "netns-req-extra" ];
            };
          };
          networking.fooOverUDP.fou9 = {
            port = 9009;
            protocol = 4;
          };
          networking.wireguard.interfaces.wg9 = {
            ips = [ "10.65.0.2/32" ];
            privateKeyFile = "/run/keys/wg9";
          };
        };
      };
    };

    tests =
      { cfg, ... }:
      {
        # Users and groups exist host-wide, and the namespace's own users.users
        # isn't carried over, so a harvested service running as one the host
        # doesn't define fails to start (217/USER). The module doesn't add them
        # to the host itself: it reports them, and they make the configuration
        # unsupported until the user declares them.
        testMissingHostUsersAndGroupsAreUnsupported = {
          expr = lib.filter (lib.hasInfix "which the host doesn't define") cfg.networking.namespaces.req.unsupported;
          expected = [
            "networking.namespaces.req.config: A service of this namespace runs as user netns-req, which the host doesn't define. Declare users.users.netns-req in the host's configuration."
            "networking.namespaces.req.config: A service of this namespace runs with group netns-req, which the host doesn't define. Declare users.groups.netns-req in the host's configuration."
            "networking.namespaces.req.config: A service of this namespace runs with group netns-req-extra, which the host doesn't define. Declare users.groups.netns-req-extra in the host's configuration."
          ];
        };

        # Kernel modules and tools the namespace's networking comes with, but
        # the host lacks, don't make it fail for certain (most modules load on
        # demand), so they're plain warnings.
        testHostKernelModulesAndToolsWarn = {
          expr = {
            kernelModules = lib.elem "req" (
              warnedNamespaces cfg "Uses kernel modules the host doesn't load at boot: fou, wireguard."
            );
            tools = lib.elem "req" (
              warnedNamespaces cfg "Its networking comes with tools the host doesn't have: wireguard-tools."
            );
          };
          expected = {
            kernelModules = true;
            tools = true;
          };
        };
      };
  }

  # awg: an AmneziaWG interface, whose kernel module package the host lacks,
  # on a host that runs a kernel other than NixOS's default. Isolated: the
  # host's kernel and module packages are host-wide, and on the merged host
  # the wg group's AmneziaWG interface (interfaces.nix) adds the package.
  {
    isolate = true;
    module = {
      boot.kernelPackages = h.pkgs.linuxPackages_latest;
      networking.namespaces.awg.config.networking.wireguard.interfaces.awg9 = {
        type = "amneziawg";
        ips = [ "10.66.0.2/32" ];
        privateKeyFile = "/run/keys/awg9";
      };
    };

    tests =
      { cfg, ... }:
      {
        # Every namespace runs on the host's kernel, so upstream's modules pick
        # kernel module packages for the host's kernel packages.
        testNestedEvaluationUsesHostKernel = {
          expr = cfg.networking.namespaces.awg.eval.config.boot.kernelPackages.kernel.version;
          expected = cfg.boot.kernelPackages.kernel.version;
        };

        # Without its module package, the amneziawg module doesn't exist on the
        # host's kernel, so awg9 can't be created: unsupported until the user
        # adds the package.
        testMissingKernelModulePackageIsUnsupported = {
          expr = lib.filter (lib.hasInfix "kernel module package") cfg.networking.namespaces.awg.unsupported;
          expected = [
            "networking.namespaces.awg.config: The namespace's networking needs the kernel module package amneziawg, which the host's boot.extraModulePackages doesn't have. Every namespace runs on the host's kernel, so without the package its modules don't exist, and the interfaces that need them can't be created. Add config.boot.kernelPackages.amneziawg to the host's boot.extraModulePackages."
          ];
        };
      };
  }

  # Each warning below shows up in one of these namespaces and not the other.
  # lab: DHCP, on a host that keeps the default hostname, the host's proxy,
  # and a sit tunnel over its moved NIC.
  # ignored: options that have no effect in a namespace.
  {
    module = {
      networking.proxy.default = "http://proxy.example:3128";
      # The sit tunnels below would otherwise add a kernel-module advisory.
      boot.kernelModules = [ "sit" ];
      networking.namespaces.lab = {
        interfaces = [ "eth2" ];
        config = {
          networking.interfaces.eth2.useDHCP = true;
          networking.proxy.default = "http://proxy.example:3128";
          networking.sits.lab9 = {
            dev = "eth2";
            remote = "192.0.2.1";
          };
        };
      };
      networking.veths.ignored = {
        ignored.interface = "ve-ign";
        _host.interface = "ve-ign-host";
      };
      networking.namespaces.ignored = {
        config = {
          networking.interfaces.ve-ign.wakeOnLan.enable = true;
          networking.hostName = "elsewhere";
          networking.extraHosts = "192.0.2.11 only-here.example";
          networking.proxy.default = "http://elsewhere.example:3128";
          networking.sits.s9 = {
            dev = "nope0";
            remote = "192.0.2.1";
          };
          systemd.network.netdevs."50-d0".netdevConfig = {
            Name = "d0";
            Kind = "dummy";
          };
        };
      };
    };

    tests =
      { cfg, ... }:
      {
        # The hostname belongs to the UTS namespace, which is the host's, so a
        # namespace's DHCP lease can rename the host. Only lab runs DHCP.
        testDhcpHostnameWarningOnlyWhereDhcpRuns = {
          expr = warnedNamespaces cfg "networking.dhcpcd.setHostname";
          expected = [ "lab" ];
        };

        # lab's dhcpcd runs as user dhcpcd, which this host defines (it runs
        # DHCP itself), so nothing is missing.
        testHostUsersCount = {
          expr = lib.any (lib.hasInfix "which the host doesn't define") cfg.networking.namespaces.lab.unsupported;
          expected = false;
        };

        # The namespace's services read the host's /etc/hosts, so entries the
        # namespace's config adds (in ignored) are ignored and warned about. The
        # ones NixOS adds itself, such as for ignored's own hostname, don't count.
        testHostsWarningOnlyWhereEntriesAreAdded = {
          expr = warnedNamespaces cfg "networking.hosts or networking.extraHosts";
          expected = [ "ignored" ];
        };

        # A namespace's hostName defaults to the host's, so only a different
        # one (in ignored) is ignored and warned about.
        testHostNameWarningOnlyWhenChanged = {
          expr = warnedNamespaces cfg "networking.hostName";
          expected = [ "ignored" ];
        };

        # Proxy variables are set for login sessions, which are the host's, so
        # only a proxy other than the host's (in ignored) is warned about.
        testProxyWarningOnlyWhenDifferent = {
          expr = warnedNamespaces cfg "networking.proxy";
          expected = [ "ignored" ];
        };

        # What the namespace's interfaces are built on must be in it too: a
        # sit over nope0, which nothing creates (ignored), warns; one over the
        # moved eth2 (lab) doesn't. Upstream has no networking.interfaces entry
        # for a tunnel's dev, so only `usedBy` catches it.
        testMissingTunnelDevWarnsOnlyWhereMissing = {
          expr = warnedNamespaces cfg "networking.sits.";
          expected = [ "ignored" ];
        };

        # Options that evaluate fine but have no effect in a namespace;
        # without a warning, the user wouldn't notice.
        testIgnoredOptionsWarn = {
          expr = lib.sort lib.lessThan (
            map (lib.removePrefix "networking.namespaces.ignored.config: ") (
              lib.filter (lib.hasPrefix "networking.namespaces.ignored.config: ") cfg.warnings
            )
          );
          expected = lib.sort lib.lessThan [
            "networking.interfaces.ve-ign: macAddress, mtu and wakeOnLan are applied by udev .link files, which never apply to interfaces created inside a namespace."
            "networking.hostName is ignored: a network namespace shares the host's hostname (\"nixos\")."
            "networking.proxy sets environment variables for login sessions (environment.sessionVariables), which are the host's. Set networking.proxy on the host, or the variables in the services that need them."
            "networking.hosts or networking.extraHosts adds entries to /etc/hosts, which the namespace's services don't read: /etc isn't per network namespace, so they read the host's /etc/hosts. Set the entries in the host's networking.hosts or networking.extraHosts."
            "networking.sits.s9: nope0 is configured but isn't in the namespace: nothing creates it there or moves it in. If it's a host NIC, list it in networking.namespaces.<n>.interfaces to move it in; otherwise make it an end of a veth in networking.veths, or set networking.interfaces.nope0.virtual = true for a tun/tap. (If networking.localCommands creates it, its address setup may still race.)"
            "systemd.network.netdevs.50-d0 is read by systemd-networkd, which doesn't run in a namespace."
          ];
        };
      };
  }

  # nd, wgn, fwd, ovs, stp, nm, ifs, wgq, wpa, iwd (bad host): each picks a
  # networking stack or daemon that doesn't run in a namespace: the networkd
  # backend, the networkd backend for WireGuard alone, the firewalld firewall
  # backend, Open vSwitch, a bridge with RSTP, NetworkManager, IfState,
  # wg-quick, wpa_supplicant and iwd.
  {
    badModule.networking.namespaces = {
      nd.config.networking = {
        useNetworkd = true;
        # So that WireGuard's networkd backend is on too, by default.
        wireguard.interfaces.wg0.privateKeyFile = "/run/keys/wg0";
      };
      wgn.config.networking.wireguard = {
        useNetworkd = true;
        interfaces.wg0.privateKeyFile = "/run/keys/wg0";
      };
      fwd.config.networking.firewall.backend = "firewalld";
      ovs.config.networking.vswitches.sw0.interfaces = { };
      stp.config.networking.bridges.br0 = {
        interfaces = [ ];
        rstp = true;
      };
      nm.config.networking.networkmanager.enable = true;
      ifs.config.networking.ifstate.enable = true;
      wgq.config.networking.wg-quick.interfaces.wg0.privateKeyFile = "/run/keys/wg0";
      wpa.config.networking.wireless.enable = true;
      iwd.config.networking.wireless.iwd.enable = true;
    };

    tests =
      { bad, ... }:
      {
        # The networkd backend generates no services to harvest, so a warning
        # would let the namespace start with no interface configured.
        # (useNetworkd also enables systemd-resolved there, whose own upstream
        # assertion fails too.)
        testNetworkdInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "useNetworkd") (h.failedWith "networking.namespaces.nd." bad);
          expected = [
            "networking.namespaces.nd.config: networking.useNetworkd is true, but systemd-networkd can't run in a namespace: it's a single system-wide daemon. None of the namespace's interfaces would be configured. Set networking.useNetworkd to false in the namespace's config; the host can still use systemd-networkd."
          ];
        };

        # WireGuard's networkd backend generates no services to harvest, so a
        # warning would let the namespace start without its WireGuard
        # interfaces.
        testWireguardNetworkdInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "wireguard.useNetworkd") (h.failedWith "networking.namespaces.wgn." bad);
          expected = [
            "networking.namespaces.wgn.config: networking.wireguard.useNetworkd is true, but systemd-networkd can't run in a namespace: it's a single system-wide daemon. None of the namespace's WireGuard interfaces would be created. Set networking.wireguard.useNetworkd to false in the namespace's config."
          ];
        };

        # networking.wireguard.useNetworkd defaults to networking.useNetworkd,
        # whose message already says that networkd doesn't run, so a namespace
        # with both (nd) gets only that one.
        testWireguardNetworkdNotRepeatedForNetworkd = {
          expr = lib.filter (lib.hasInfix "wireguard.useNetworkd") (h.failedWith "networking.namespaces.nd." bad);
          expected = [ ];
        };

        # firewalld isn't harvested, so a warning would let the namespace
        # start with no firewall while its config enables one.
        testFirewalldInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "firewalld") (h.failedWith "networking.namespaces.fwd." bad);
          expected = [
            "networking.namespaces.fwd.config: networking.firewall.backend is \"firewalld\", but firewalld can't run in a namespace: it's a single system-wide daemon with a fixed D-Bus name, configured in the host's /etc/firewalld. The namespace would have no firewall. Set networking.firewall.backend to \"nftables\" or \"iptables\"."
          ];
        };

        # Open vSwitch's daemon doesn't run in the namespace, so a warning
        # would let the namespace start without its switches.
        testVswitchesInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "networking.vswitches") (h.failedWith "networking.namespaces.ovs." bad);
          expected = [
            "networking.namespaces.ovs.config: networking.vswitches needs Open vSwitch, but Open vSwitch can't run in a namespace: its daemon is a single system-wide one. Run Open vSwitch on the host, and move its ports into the namespace with networking.namespaces.<name>.interfaces."
          ];
        };
        # mstpd isn't harvested, so the bridge's unit would bind to the
        # host's mstpd, or fail to come up without one.
        testRstpInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "rstp") (h.failedWith "networking.namespaces.stp." bad);
          expected = [
            "networking.namespaces.stp.config: networking.bridges.br0.rstp is true, but RSTP needs mstpd, which can't run in a namespace: it's a single system-wide daemon with no notion of namespaces. br0 would be tied to the host's mstpd, or fail to come up without one. Set networking.bridges.br0.rstp to false in the namespace's config."
          ];
        };

        # NetworkManager isn't harvested, so a warning would let the namespace
        # start with no interface configured.
        testNetworkManagerInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "networking.networkmanager") (h.failedWith "networking.namespaces.nm." bad);
          expected = [
            "networking.namespaces.nm.config: networking.networkmanager.enable is true, but NetworkManager can't run in a namespace: it's a single system-wide daemon with a fixed D-Bus name. None of the namespace's interfaces would be configured. Configure them with NixOS's scripted networking options, such as networking.interfaces, in the namespace's config; the host can still use NetworkManager."
          ];
        };

        # IfState isn't harvested, so a warning would let the namespace start
        # with no interface configured.
        testIfstateInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "networking.ifstate.enable is true") (h.failedWith "networking.namespaces.ifs." bad);
          expected = [
            "networking.namespaces.ifs.config: networking.ifstate.enable is true, but IfState doesn't run in a namespace: the module doesn't move its service into the namespace. None of the namespace's interfaces would be configured. Configure them with NixOS's scripted networking options, such as networking.interfaces, in the namespace's config."
          ];
        };

        # wg-quick isn't harvested, so a warning would let the namespace start
        # without its WireGuard interfaces.
        testWgQuickInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "networking.wg-quick") (h.failedWith "networking.namespaces.wgq." bad);
          expected = [
            "networking.namespaces.wgq.config: networking.wg-quick.interfaces is set, but wg-quick doesn't run in a namespace: the module doesn't move its services into the namespace, and its dns option would change the host's resolv.conf. None of these WireGuard interfaces would be created. Use networking.wireguard.interfaces in the namespace's config instead."
          ];
        };

        # wpa_supplicant and iwd aren't harvested, so a warning would let the
        # namespace start with no wireless interface connected.
        testWirelessInNamespaceIsRejected = {
          expr =
            lib.filter (lib.hasInfix "networking.wireless") (h.failedWith "networking.namespaces.wpa." bad)
            ++ lib.filter (lib.hasInfix "networking.wireless") (h.failedWith "networking.namespaces.iwd." bad);
          expected = [
            "networking.namespaces.wpa.config: networking.wireless.enable is true, but wpa_supplicant doesn't run in a namespace: it hard-codes paths under /run/wpa_supplicant and has a single D-Bus name. No wireless interface in the namespace would connect. Keep networking.wireless in the host's configuration."
            "networking.namespaces.iwd.config: networking.wireless.iwd.enable is true, but iwd can't run in a namespace: it's controlled only over D-Bus, where its name allows a single instance. No wireless interface in the namespace would connect. Keep networking.wireless.iwd in the host's configuration."
          ];
        };
      };
  }
]
