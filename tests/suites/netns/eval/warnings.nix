# Warnings for configuration with no effect, or a surprising one.
{ lib, h }:
let
  m = h.messages;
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
            (h.inNamespace "req" (m.unsupported.missingHostUser { user = "netns-req"; }))
            (h.inNamespace "req" (m.unsupported.missingHostGroup { group = "netns-req"; }))
            (h.inNamespace "req" (m.unsupported.missingHostGroup { group = "netns-req-extra"; }))
          ];
        };

        # Kernel modules and tools the namespace's networking comes with, but
        # the host lacks, don't make it fail for certain (most modules load on
        # demand), so they're plain warnings.
        testHostKernelModulesAndToolsWarn = {
          expr = {
            kernelModules = lib.elem "req" (
              warnedNamespaces cfg (
                m.advisory.kernelModulesNotLoadedAtBoot {
                  modules = [
                    "fou"
                    "wireguard"
                  ];
                }
              )
            );
            tools = lib.elem "req" (
              warnedNamespaces cfg (m.advisory.missingHostTools { tools = [ "wireguard-tools" ]; })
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
            (h.inNamespace "awg" (m.unsupported.missingHostKernelModulePackage { package = "amneziawg"; }))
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
            (m.unsupported.udevSettingsOnCreatedInterface { interface = "ve-ign"; })
            (m.unsupported.hostNameIgnored { hostName = "nixos"; })
            m.unsupported.proxyEnvVars
            m.unsupported.etcHostsEntries
            (m.unsupported.interfaceNotInNamespace {
              options = [ "networking.sits.s9" ];
              interface = "nope0";
            })
            (m.unsupported.systemdNetworkNetdevOrNetwork { entry = "netdevs.50-d0"; })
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
            (h.inNamespace "nd" m.rejected.useNetworkd)
          ];
        };

        # WireGuard's networkd backend generates no services to harvest, so a
        # warning would let the namespace start without its WireGuard
        # interfaces.
        testWireguardNetworkdInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "wireguard.useNetworkd") (h.failedWith "networking.namespaces.wgn." bad);
          expected = [
            (h.inNamespace "wgn" m.rejected.wireguardUseNetworkd)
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
            (h.inNamespace "fwd" m.rejected.firewalldBackend)
          ];
        };

        # Open vSwitch's daemon doesn't run in the namespace, so a warning
        # would let the namespace start without its switches.
        testVswitchesInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "networking.vswitches") (h.failedWith "networking.namespaces.ovs." bad);
          expected = [
            (h.inNamespace "ovs" m.rejected.vswitches)
          ];
        };
        # mstpd isn't harvested, so the bridge's unit would bind to the
        # host's mstpd, or fail to come up without one.
        testRstpInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "rstp") (h.failedWith "networking.namespaces.stp." bad);
          expected = [
            (h.inNamespace "stp" (m.rejected.bridgeRstp { bridge = "br0"; }))
          ];
        };

        # NetworkManager isn't harvested, so a warning would let the namespace
        # start with no interface configured.
        testNetworkManagerInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "networking.networkmanager") (h.failedWith "networking.namespaces.nm." bad);
          expected = [
            (h.inNamespace "nm" m.rejected.networkmanagerEnabled)
          ];
        };

        # IfState isn't harvested, so a warning would let the namespace start
        # with no interface configured.
        testIfstateInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "networking.ifstate.enable is true") (h.failedWith "networking.namespaces.ifs." bad);
          expected = [
            (h.inNamespace "ifs" m.rejected.ifstateEnabled)
          ];
        };

        # wg-quick isn't harvested, so a warning would let the namespace start
        # without its WireGuard interfaces.
        testWgQuickInNamespaceIsRejected = {
          expr = lib.filter (lib.hasInfix "networking.wg-quick") (h.failedWith "networking.namespaces.wgq." bad);
          expected = [
            (h.inNamespace "wgq" m.rejected.wgQuickInterfaces)
          ];
        };

        # wpa_supplicant and iwd aren't harvested, so a warning would let the
        # namespace start with no wireless interface connected.
        testWirelessInNamespaceIsRejected = {
          expr =
            lib.filter (lib.hasInfix "networking.wireless") (h.failedWith "networking.namespaces.wpa." bad)
            ++ lib.filter (lib.hasInfix "networking.wireless") (h.failedWith "networking.namespaces.iwd." bad);
          expected = [
            (h.inNamespace "wpa" m.rejected.wirelessEnabled)
            (h.inNamespace "iwd" m.rejected.iwdEnabled)
          ];
        };
      };
  }
]
