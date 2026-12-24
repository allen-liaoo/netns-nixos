# What the extras' options on networking.veths ends (address, routes,
# masquerade) become in native options, on the host and in a namespace.
# Whether the veths carry traffic is the VM test's job
# (tests/extras/vm/veths.nix).
#
#   [vh] ve-vh ── ve-vh-host (host, masqueraded)
#   [va] ve-va ── ve-vg [vg] (masqueraded)
{ lib, h }:
let
  # Interface addresses and routes, without the options left at their
  # defaults.
  addressesOf = map (address: { inherit (address) address prefixLength; });
  routesOf = map (route: { inherit (route) address prefixLength via; });
  interfacesIn = ns: cfg: cfg.networking.namespaces.${ns}.eval.config.networking.interfaces;
in
{
  module = {
    networking.veths = {
      vh = {
        ve-vh = {
          namespace = "vh";
          address = "10.230.0.2/30";
          routes = [ "192.168.1.0/24" ];
        };
        ve-vh-host = {
          address = "10.230.0.1/30";
          masquerade = true;
        };
      };
      vg = {
        ve-va = {
          namespace = "va";
          address = "10.231.0.2/30";
          routes = [ "0.0.0.0/0" ];
        };
        ve-vg = {
          namespace = "vg";
          address = "10.231.0.1/30";
          masquerade = true;
        };
      };
    };
    networking.namespaces = {
      vh = { };
      va = { };
      vg = { };
    };
  };

  badModule = {
    # Routes through an end without an address.
    networking.veths.vr = {
      ve-vr = {
        namespace = "vr";
        routes = [ "192.168.1.0/24" ];
      };
      ve-vr-host = { };
    };
    networking.namespaces.vr = { };
  };

  tests =
    { cfg, bad }:
    {
      # An end's `address` and `routes` go into the networking.interfaces of
      # wherever the end is, the routes through the peer's address.
      testVethEndInterfaces = {
        expr = {
          vh = {
            addresses = addressesOf (interfacesIn "vh" cfg).ve-vh.ipv4.addresses;
            routes = routesOf (interfacesIn "vh" cfg).ve-vh.ipv4.routes;
          };
          host = addressesOf cfg.networking.interfaces.ve-vh-host.ipv4.addresses;
          va = routesOf (interfacesIn "va" cfg).ve-va.ipv4.routes;
        };
        expected = {
          vh = {
            addresses = [
              {
                address = "10.230.0.2";
                prefixLength = 30;
              }
            ];
            routes = [
              {
                address = "192.168.1.0";
                prefixLength = 24;
                via = "10.230.0.1";
              }
            ];
          };
          host = [
            {
              address = "10.230.0.1";
              prefixLength = 30;
            }
          ];
          va = [
            {
              address = "0.0.0.0";
              prefixLength = 0;
              via = "10.231.0.1";
            }
          ];
        };
      };

      # `masquerade` uses the NAT of wherever the end is: the host's for a
      # host end, the namespace's for a namespace end, and not the other's.
      testVethEndMasquerade = {
        expr = {
          host = cfg.networking.nat.internalInterfaces;
          vg = {
            inherit (cfg.networking.namespaces.vg.eval.config.networking.nat) enable internalInterfaces;
          };
          va = cfg.networking.namespaces.va.eval.config.networking.nat.enable;
        };
        expected = {
          host = [ "ve-vh-host" ];
          vg = {
            enable = true;
            internalInterfaces = [ "ve-vg" ];
          };
          va = false;
        };
      };

      # Routes need the peer's address as their gateway. Without it, they
      # would silently be missing.
      testVethEndRoutesNeedPeerAddress = {
        expr = h.failedWith "networking.veths.vr" bad;
        expected = [
          "networking.veths.vr.ve-vr.routes is set, but the other end of networking.veths.vr has no `address`. The routes go through that address, so they aren't added. Set `address` on the other end."
        ];
      };
    };
}
