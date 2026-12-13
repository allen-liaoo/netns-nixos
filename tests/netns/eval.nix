# Evaluation-only check: evaluates one host with a few namespaces and checks
# what only an evaluation can show, quickly and on every system:
#   - which upstream units move into a namespace (harvesting),
#   - the warnings and assertions users get,
#   - configuration that guards against what a VM test can't reliably
#     provoke (a boot race).
# Whatever a VM test can show by running it (traffic, DNS, start and stop,
# ordering cycles) is tested there instead. This check builds only a small
# JSON file, not the units or the system.
#
# The tests use nixpkgs' lib.debug.runTests: each is `{ expr; expected; }`,
# with a comment saying why it's there. A failure prints every failed test
# with its expected and actual value, not only the first.
{
  nixpkgs,
  system,
  module,
}:
let
  inherit (nixpkgs) lib;
  pkgs = nixpkgs.legacyPackages.${system};

  # What any NixOS system needs to evaluate.
  base = {
    system.stateVersion = "26.11";
    boot.loader.grub.enable = false;
    fileSystems."/" = {
      device = "/dev/null";
      fsType = "ext4";
    };
  };

  # Configuration that fails assertions: veth names the kernel rejects, and
  # services and a container attached to a namespace that isn't declared or
  # is disabled. A host of their own: the main one must have no failed
  # assertions.
  badNames =
    (nixpkgs.lib.nixosSystem {
      inherit system;
      modules = [
        module
        base
        {
          networking.namespaces.names.veths = {
            ve-name-too-long.peer.name = "ve-ok-host";
            ve-exactly-15ch.peer.name = "ve:colon";
          };
          containers.lost = {
            networkNamespaceName = "nope";
            config.system.stateVersion = "26.11";
          };
          networking.namespaces.off.enable = false;
          systemd.services.typo = {
            script = "true";
            networkNamespace = "nope";
          };
          systemd.services.disabled = {
            script = "true";
            networkNamespace = "off";
          };
          # Sockets in names whose service isn't attached: by the socket's
          # name (leaky.service) and by Service= (other.service). acc's
          # template service (Accept=) is attached.
          systemd.sockets.leaky = {
            listenStreams = [ "9001" ];
            networkNamespace = "names";
          };
          systemd.services.leaky.script = "true";
          systemd.sockets.named = {
            listenStreams = [ "9002" ];
            socketConfig.Service = "other.service";
            networkNamespace = "names";
          };
          systemd.services.other.script = "true";
          systemd.sockets.acc = {
            listenStreams = [ "9003" ];
            socketConfig.Accept = true;
            networkNamespace = "names";
          };
          systemd.services."acc@" = {
            script = "true";
            networkNamespace = "names";
          };
        }
      ];
    }).config;

  sys = nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      module
      base
      {
        networking.nftables.enable = true;

        # vpn: a bit of every networking module that gets harvested, a moved
        # NIC (eth1), a veth, one service that isn't networking (foo) and an
        # attached service on the host (torrent).
        networking.namespaces.vpn = {
          veths.ve-vpn.peer.name = "ve-vpn-host";
          interfaces = [ "eth1" ];
          config = {
            networking.interfaces.eth1.ipv4.addresses = [
              {
                address = "192.0.2.2";
                prefixLength = 24;
              }
            ];
            networking.interfaces.ve-vpn.ipv4.addresses = [
              {
                address = "10.250.0.2";
                prefixLength = 30;
              }
            ];
            networking.defaultGateway = {
              address = "10.250.0.1";
              interface = "ve-vpn";
            };
            networking.firewall.allowedTCPPorts = [ 8080 ];
            networking.nat = {
              enable = true;
              internalInterfaces = [ "ve-lab" ];
              externalInterface = "wg0";
            };
            networking.fooOverUDP.fou0 = {
              port = 9001;
              protocol = 4;
            };
            networking.wireguard.interfaces.wg0 = {
              ips = [ "10.64.0.2/32" ];
              privateKeyFile = "/run/keys/wg0";
              # Each peer gets a unit of its own, which is harvested too.
              peers = [
                {
                  name = "p0";
                  publicKey = "IujkG119YPr2cVQzJkSLYCdjpHIDjvr/qH1w1tdKswY=";
                  allowedIPs = [ "10.64.0.1/32" ];
                }
              ];
            };
            networking.nameservers = [ "10.64.0.1" ];
            systemd.services.foo = {
              script = "true";
              wantedBy = [ "multi-user.target" ];
            };
          };
        };

        # lab: DHCP on a host that keeps the default hostname. Its attached
        # service (lab-probe) doesn't require the firewall.
        networking.namespaces.lab = {
          interfaces = [ "eth2" ];
          requireFirewall = false;
          config.networking.interfaces.eth2.useDHCP = true;
        };

        # ignored: options that have no effect in a namespace.
        networking.namespaces.ignored = {
          veths.ve-ign.peer.name = "ve-ign-host";
          config = {
            networking.interfaces.ve-ign.wakeOnLan.enable = true;
            networking.hostName = "elsewhere";
            systemd.network.netdevs."50-d0".netdevConfig = {
              Name = "d0";
              Kind = "dummy";
            };
          };
        };

        # ipt: the iptables firewall instead of nftables.
        networking.namespaces.ipt = {
          veths.ve-ipt.peer.name = "ve-ipt-host";
          config = {
            networking.nftables.enable = false;
            networking.interfaces.ve-ipt.ipv4.addresses = [
              {
                address = "10.251.0.2";
                prefixLength = 30;
              }
            ];
          };
        };

        networking.interfaces.ve-vpn-host.ipv4.addresses = [
          {
            address = "10.250.0.1";
            prefixLength = 30;
          }
        ];
        systemd.services.torrent = {
          script = "sleep infinity";
          networkNamespace = "vpn";
        };
        systemd.services.lab-probe = {
          script = "sleep infinity";
          networkNamespace = "lab";
        };
        # A socket-activated service in vpn.
        systemd.sockets.echo = {
          listenStreams = [ "8080" ];
          socketConfig.Accept = true;
          networkNamespace = "vpn";
        };
        systemd.services."echo@" = {
          script = "cat";
          serviceConfig.StandardInput = "socket";
          networkNamespace = "vpn";
        };
        # A NixOS container in vpn.
        containers.ct = {
          networkNamespaceName = "vpn";
          autoStart = true;
          config = {
            system.stateVersion = "26.11";
            networking.firewall.enable = false;
          };
        };
      }
    ];
  };

  cfg = sys.config;
  vpn = cfg.networking.namespaces.vpn;
  harvested = lib.attrNames vpn.harvested;
  failedAssertions = map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
  # Namespaces whose config got a warning starting with `prefix`.
  warnedNamespaces =
    prefix:
    lib.unique (
      lib.concatMap (
        w:
        let
          m = builtins.match "networking\\.namespaces\\.([^.]+)\\.config: (.*)" w;
        in
        lib.optional (m != null && lib.hasPrefix prefix (lib.elemAt m 1)) (lib.head m)
      ) cfg.warnings
    );

  # ------------------------------------------------------------ tests

  tests = {
    # A failed assertion stops nixos-rebuild: this configuration must be
    # accepted as is.
    testNoAssertionFails = {
      expr = failedAssertions;
      expected = [ ];
    };

    # --- Harvesting: which upstream units are redefined in the namespace.

    # Only units from upstream's networking modules are redefined in a
    # namespace. A missing one silently doesn't run there; an extra one runs
    # where it doesn't belong.
    testHarvestsVpnsNetworkingServices = {
      expr = harvested;
      expected = [
        "fou0-fou-encap"
        "network-addresses-eth1"
        "network-addresses-ve-vpn"
        "nftables"
        "wireguard-wg0"
        "wireguard-wg0-peer-p0"
      ];
    };

    # A service that isn't networking (foo) would lose the rest of its
    # config in the namespace, so it isn't moved; the user is told to attach
    # it with networkNamespace instead.
    testWarnsAboutNonNetworkingService = {
      expr = {
        moved = lib.elem "foo" harvested;
        warned = lib.any (lib.hasInfix "foo.service") cfg.warnings;
      };
      expected = {
        moved = false;
        warned = true;
      };
    };

    # --- A NIC moved in with `interfaces` (eth1).

    # Between boot and the move, eth1 is on the host, where root's dhcpcd
    # would otherwise configure it. A VM test can't reliably provoke that
    # race, so this checks the guard.
    testRootDhcpcdLeavesMovedNicAlone = {
      expr = lib.elem "eth1" cfg.networking.dhcpcd.denyInterfaces;
      expected = true;
    };

    # That warning is for addresses set on the host's side, which the move
    # drops. eth1's are set in vpn's config, where they belong.
    testNamespaceAddressesOnMovedNicDontWarn = {
      expr = lib.filter (lib.hasInfix "interfaces.eth1") cfg.warnings;
      expected = [ ];
    };

    # --- Interfaces created in or moved into a namespace.

    # They come up after the namespace's pre-network units (i.e. the
    # firewall), whichever backend loads it, so they never exist without its
    # rules. A VM test can't reliably catch them coming up first.
    testInterfacesWaitForPreNetworkUnits = {
      expr = lib.mapAttrs (u: fw: lib.elem fw cfg.systemd.services.${u}.after) {
        netns-vpn-veth-ve-vpn = "netns-vpn-nftables.service";
        netns-vpn-move-eth1 = "netns-vpn-nftables.service";
        netns-ipt-veth-ve-ipt = "netns-ipt-firewall.service";
      };
      expected = {
        netns-vpn-veth-ve-vpn = true;
        netns-vpn-move-eth1 = true;
        netns-ipt-veth-ve-ipt = true;
      };
    };

    # A name the kernel rejects would evaluate, and fail `ip link add` at
    # boot. Exactly 15 characters is allowed.
    testInvalidVethNamesAreRejected = {
      expr = lib.sort lib.lessThan (
        lib.filter (lib.hasPrefix "networking.namespaces.names.") (
          map (a: a.message) (lib.filter (a: !a.assertion) badNames.assertions)
        )
      );
      expected = lib.sort lib.lessThan [
        "networking.namespaces.names.veths.ve-name-too-long: \"ve-name-too-long\" isn't a valid interface name: at most 15 characters, not \".\" or \"..\", and no \"/\", \":\" or whitespace."
        "networking.namespaces.names.veths.ve-exactly-15ch.peer.name: \"ve:colon\" isn't a valid interface name: at most 15 characters, not \".\" or \"..\", and no \"/\", \":\" or whitespace."
      ];
    };

    # --- Attached services.

    # With requireFirewall (the default), an attached service doesn't start
    # without its namespace's firewall and stops with it: BindsTo= plus a
    # direct After=. Without, it only pulls the namespace in.
    testRequireFirewall =
      let
        deps = u: fw: {
          bound = lib.elem fw cfg.systemd.services.${u}.bindsTo;
          ordered = lib.elem fw cfg.systemd.services.${u}.after;
        };
      in
      {
        expr = {
          torrent = deps "torrent" "netns-vpn-nftables.service";
          lab-probe = deps "lab-probe" "netns-lab-nftables.service";
        };
        expected = {
          torrent = {
            bound = true;
            ordered = true;
          };
          lab-probe = {
            bound = false;
            ordered = false;
          };
        };
      };

    # networkNamespaceName sets upstream's networkNamespace path and attaches
    # container@ct like any service in vpn. The path alone wouldn't wait for
    # the namespace, stop with it, or use its DNS.
    testContainerIsAttached =
      let
        unit = cfg.systemd.services."container@ct";
      in
      {
        expr = {
          path = cfg.containers.ct.networkNamespace;
          bound = lib.all (u: lib.elem u unit.bindsTo) [
            "netns@vpn.service"
            "netns-vpn-nftables.service"
          ];
          online = lib.elem "netns-vpn-online.target" unit.after;
          inherit (unit.serviceConfig) NetworkNamespacePath;
        };
        expected = {
          path = "/run/netns/vpn";
          bound = true;
          online = true;
          NetworkNamespacePath = "/run/netns/vpn";
        };
      };

    # A service attached to a namespace that isn't declared, or is disabled,
    # would otherwise run on the host, unconfined. The container lost isn't
    # reported a second time as container@lost.
    testUnenabledNetworkNamespaceIsRejected = {
      expr = lib.sort lib.lessThan (
        lib.filter (lib.hasPrefix "systemd.services.") (
          map (a: a.message) (lib.filter (a: !a.assertion) badNames.assertions)
        )
      );
      expected = lib.sort lib.lessThan [
        "systemd.services.typo.networkNamespace: \"nope\" isn't an enabled namespace in networking.namespaces."
        "systemd.services.disabled.networkNamespace: \"off\" isn't an enabled namespace in networking.namespaces."
      ];
    };

    # A socket in vpn is bound there, and to the namespace and its firewall.
    # Unlike a service, it isn't ordered after the online target: sockets
    # start before basic.target, and some harvested units come after it.
    testSocketIsAttached =
      let
        unit = cfg.systemd.sockets.echo;
      in
      {
        expr = {
          inherit (unit.socketConfig) NetworkNamespacePath;
          bound = lib.all (u: lib.elem u unit.bindsTo) [
            "netns@vpn.service"
            "netns-vpn-nftables.service"
          ];
          afterOnline = lib.elem "netns-vpn-online.target" unit.after;
        };
        expected = {
          NetworkNamespacePath = "/run/netns/vpn";
          bound = true;
          afterOnline = false;
        };
      };

    # The service a socket activates must be in the same namespace, or it
    # would make its own connections from the host. Found through the
    # socket's name, Service=, or the template for Accept=.
    testSocketServiceMustBeAttached = {
      expr = lib.sort lib.lessThan (
        lib.filter (lib.hasPrefix "systemd.sockets.") (
          map (a: a.message) (lib.filter (a: !a.assertion) badNames.assertions)
        )
      );
      expected = lib.sort lib.lessThan [
        "systemd.sockets.leaky.networkNamespace: its service leaky.service isn't attached. Set systemd.services.\"leaky\".networkNamespace = \"names\"."
        "systemd.sockets.named.networkNamespace: its service other.service isn't attached. Set systemd.services.\"other\".networkNamespace = \"names\"."
      ];
    };

    # A name that isn't a declared namespace would leave the container with a
    # path nothing creates.
    testUndeclaredContainerNamespaceIsRejected = {
      expr = lib.filter (lib.hasPrefix "containers.") (
        map (a: a.message) (lib.filter (a: !a.assertion) badNames.assertions)
      );
      expected = [
        "containers.lost.networkNamespaceName: \"nope\" isn't an enabled namespace in networking.namespaces."
      ];
    };

    # --- Warnings for configuration with no effect, or a surprising one.

    # The hostname belongs to the UTS namespace, which is the host's, so a
    # namespace's DHCP lease can rename the host. Only lab runs DHCP.
    testDhcpHostnameWarningOnlyWhereDhcpRuns = {
      expr = warnedNamespaces "networking.dhcpcd.setHostname";
      expected = [ "lab" ];
    };

    # A namespace's hostName defaults to the host's, so only a different one
    # (in ignored) is ignored and warned about.
    testHostNameWarningOnlyWhenChanged = {
      expr = warnedNamespaces "networking.hostName";
      expected = [ "ignored" ];
    };

    # Options that evaluate fine but have no effect in a namespace; without
    # a warning, the user wouldn't notice.
    testIgnoredOptionsWarn = {
      expr = lib.sort lib.lessThan (
        map (lib.removePrefix "networking.namespaces.ignored.config: ") (
          lib.filter (lib.hasPrefix "networking.namespaces.ignored.config: ") cfg.warnings
        )
      );
      expected = lib.sort lib.lessThan [
        "networking.interfaces.ve-ign: macAddress, mtu and wakeOnLan are applied by udev .link files, which never apply to interfaces created inside a namespace."
        "networking.hostName is ignored: a network namespace shares the host's hostname (\"nixos\")."
        "systemd.network.netdevs.50-d0 is read by systemd-networkd, which doesn't run in a namespace."
      ];
    };
  };
in
builtins.seq
  (lib.debug.throwTestFailures {
    failures = lib.debug.runTests tests;
    description = "netns eval tests";
  })
  (
    pkgs.writeText "netns-eval-check.json" (
      builtins.toJSON {
        inherit harvested;
        inherit (cfg) warnings;
        # Forces evaluation of every unit this module generates, plus the
        # consumer, without making the check build them. Not the whole
        # system: on some platforms (armv6l, armv7l, powerpc64le) nixpkgs'
        # default NixOS system doesn't evaluate, for reasons unrelated to
        # this module.
        units = map (u: builtins.unsafeDiscardStringContext cfg.systemd.units.${u}.unit.drvPath) (
          lib.filter (u: lib.hasPrefix "netns" u || u == "torrent.service") (lib.attrNames cfg.systemd.units)
        );
      }
    )
  )
