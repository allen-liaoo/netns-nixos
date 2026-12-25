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
            "networking.sits.s9: nope0 is configured but isn't in the namespace: nothing creates it there or moves it in. If it's a host NIC, list it in networking.namespaces.<n>.interfaces to move it in; otherwise make it an end of a veth in networking.veths, or set networking.interfaces.nope0.virtual = true for a tun/tap. (If networking.localCommands creates it, its address setup may still race.)"
            "systemd.network.netdevs.50-d0 is read by systemd-networkd, which doesn't run in a namespace."
          ];
        };
      };
  }

  # nd, fwd, ovs (bad host): each picks a networking stack or daemon that
  # can't run in a namespace: the networkd backend, the firewalld firewall
  # backend and Open vSwitch.
  {
    badModule.networking.namespaces = {
      nd.config.networking.useNetworkd = true;
      fwd.config.networking.firewall.backend = "firewalld";
      ovs.config.networking.vswitches.sw0.interfaces = { };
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
      };
  }
]
