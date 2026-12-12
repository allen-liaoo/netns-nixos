# Evaluation-only check: evaluates a host with one namespace and checks
# which services are harvested and which are warned about. It builds only a
# small JSON file, not the units or the system.
{
  nixpkgs,
  system,
  module,
}:
let
  inherit (nixpkgs) lib;
  pkgs = nixpkgs.legacyPackages.${system};

  sys = nixpkgs.lib.nixosSystem {
    inherit system;
    modules = [
      module
      {
        system.stateVersion = "26.11";
        boot.loader.grub.enable = false;
        fileSystems."/" = {
          device = "/dev/null";
          fsType = "ext4";
        };
        networking.nftables.enable = true;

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
              peers = [ ];
            };
            networking.nameservers = [ "10.64.0.1" ];
            # Not a networking service: must be warned about, not harvested.
            systemd.services.foo = {
              script = "true";
              wantedBy = [ "multi-user.target" ];
            };
          };
        };

        # DHCP on a host that keeps the default hostname: the lease could
        # rename the host.
        networking.namespaces.lab = {
          interfaces = [ "eth2" ];
          config.networking.interfaces.eth2.useDHCP = true;
        };

        # Options that are ignored in a namespace, each with a warning.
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
      }
    ];
  };

  cfg = sys.config;
  harvested = lib.attrNames cfg.networking.namespaces.vpn.harvested;
  failedAssertions = map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);

  expectedHarvest = [
    "fou0-fou-encap"
    "network-addresses-eth1"
    "network-addresses-ve-vpn"
    "nftables"
    "wireguard-wg0"
  ];

  checks = [
    (lib.assertMsg (failedAssertions == [ ]) "failed assertions: ${lib.concatStringsSep "; " failedAssertions}")
    (lib.assertMsg (harvested == expectedHarvest) "harvested ${toString harvested}, expected ${toString expectedHarvest}")
    (lib.assertMsg (lib.any (lib.hasInfix "foo.service") cfg.warnings) "no warning about foo.service")
    (lib.assertMsg (!lib.elem "foo" harvested) "foo was harvested")
    # wireguard-wg0.service is only pulled in by wireguard-wg0.target.
    (lib.assertMsg (lib.elem "netns-vpn-wireguard-wg0.service" (
      cfg.systemd.targets.netns-vpn-wireguard-wg0.wants or [ ]
    )) "wireguard-wg0.target isn't harvested, so nothing starts wireguard-wg0")
    (lib.assertMsg (lib.elem "netns-vpn-online.target" cfg.systemd.targets.netns-vpn-wireguard-wg0.wantedBy
    ) "wireguard-wg0.target isn't wanted by the namespace's online target")
    (lib.assertMsg (
      cfg.systemd.services.torrent.serviceConfig.NetworkNamespacePath == "/run/netns/vpn"
    ) "torrent isn't attached to the namespace")
    (lib.assertMsg (cfg.systemd.services ? netns-vpn-move-eth1) "no move unit for eth1")
    (lib.assertMsg (lib.elem "netns-vpn-move-eth1.service" cfg.systemd.services.netns-vpn-network-addresses-eth1.bindsTo
    ) "eth1's address service isn't bound to its move unit")
    (lib.assertMsg (lib.elem "eth1" cfg.networking.dhcpcd.denyInterfaces) "root's dhcpcd may grab eth1")
    (lib.assertMsg (!lib.any (w: lib.hasInfix "interfaces.eth1" w) cfg.warnings) "a warning mentions eth1")
    (lib.assertMsg (lib.any (w: lib.hasPrefix "networking.namespaces.lab.config: networking.dhcpcd.setHostname" w) cfg.warnings
    ) "no setHostname warning for lab")
    (lib.assertMsg (!lib.any (w: lib.hasPrefix "networking.namespaces.vpn.config: networking.dhcpcd.setHostname" w) cfg.warnings
    ) "setHostname warning for vpn, which has no DHCP")
    (lib.assertMsg (lib.all (m: lib.elem "networking.namespaces.ignored.config: ${m}" cfg.warnings) [
      "networking.interfaces.ve-ign: macAddress, mtu and wakeOnLan are applied by udev .link files, which never apply to links created inside a namespace."
      "networking.hostName is ignored: a network namespace shares the host's hostname (\"nixos\")."
      "systemd.network.netdevs.50-d0 is read by systemd-networkd, which doesn't run in a namespace."
    ]) "missing a warning for an ignored option in netns ignored")
    (lib.assertMsg (!lib.any (w: lib.hasPrefix "networking.namespaces.vpn.config: networking.hostName" w) cfg.warnings
    ) "hostName warning for vpn, which keeps the host's")
  ];
in
assert lib.all lib.id checks;
pkgs.writeText "netns-eval-check.json" (
  builtins.toJSON {
    inherit harvested;
    inherit (cfg) warnings;
    # Forces evaluation of every unit this module generates, plus the
    # consumer, without making the check build them. Not the whole system:
    # on some platforms (armv6l, armv7l, powerpc64le) nixpkgs' default NixOS
    # system doesn't evaluate, for reasons unrelated to this module.
    units = map (u: builtins.unsafeDiscardStringContext cfg.systemd.units.${u}.unit.drvPath) (
      lib.filter (u: lib.hasPrefix "netns" u || u == "torrent.service") (lib.attrNames cfg.systemd.units)
    );
  }
)
