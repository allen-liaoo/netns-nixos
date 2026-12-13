# Harvesting: which upstream units are redefined in a namespace.
#
# vpn: a bit of every networking module that gets harvested, a veth, and one
# service that isn't networking (foo).
{ lib, ... }:
{
  module = {
    networking.namespaces.vpn = {
      veths.ve-vpn.peer.name = "ve-vpn-host";
      config = {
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
    networking.interfaces.ve-vpn-host.ipv4.addresses = [
      {
        address = "10.250.0.1";
        prefixLength = 30;
      }
    ];
  };

  tests =
    { cfg, ... }:
    let
      harvested = lib.attrNames cfg.networking.namespaces.vpn.harvested;
    in
    {
      # Only units from upstream's networking modules are redefined in a
      # namespace. A missing one silently doesn't run there; an extra one
      # runs where it doesn't belong.
      testHarvestsVpnsNetworkingServices = {
        expr = harvested;
        expected = [
          "fou0-fou-encap"
          "network-addresses-ve-vpn"
          "nftables"
          "wireguard-wg0"
          "wireguard-wg0-peer-p0"
        ];
      };

      # A service that isn't networking (foo) would lose the rest of its
      # config in the namespace, so it isn't moved; the user is told to
      # attach it with networkNamespace instead.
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
    };
}
