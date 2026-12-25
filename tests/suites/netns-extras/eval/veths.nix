# What the extras' options on networking.veths ends (addresses, routes,
# masquerade) become in native options, on the host and in a namespace.
# Whether the veths carry traffic is the VM test's job
# (tests/suites/netns-extras/vm/veths.nix).
{ lib, h }:
let
  # Interface addresses and routes, without the options left at their
  # defaults.
  addressesOf = map (address: { inherit (address) address prefixLength; });
  routesOf = map (route: { inherit (route) address prefixLength via; });
  interfacesIn = ns: cfg: cfg.networking.namespaces.${ns}.eval.config.networking.interfaces;
in
[
  # Both tests read both pairs:
  #   [vh] ve-vh ── ve-vh-host (host, masqueraded), IPv4 and IPv6
  #   [va] ve-va ── ve-vg [vg] (masqueraded), IPv4 only
  {
    module = {
      networking.veths = {
        vh = {
          vh = {
            interface = "ve-vh";
            addresses = [
              "10.230.0.2/30"
              "fd00:230::2/64"
            ];
            routes = [
              "192.168.1.0/24"
              "fd00:1::/64"
            ];
          };
          _host = {
            interface = "ve-vh-host";
            addresses = [
              "10.230.0.1/30"
              "fd00:230::1/64"
            ];
            masquerade = true;
          };
        };
        vg = {
          va = {
            interface = "ve-va";
            addresses = [ "10.231.0.2/30" ];
            routes = [ "0.0.0.0/0" ];
          };
          vg = {
            interface = "ve-vg";
            addresses = [ "10.231.0.1/30" ];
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

    tests =
      { cfg, ... }:
      {
        # An end's `addresses` and `routes` go into the networking.interfaces of
        # wherever the end is, by family, each route through the peer's address
        # of its family.
        testVethEndInterfaces = {
          expr = {
            vh = {
              addresses = addressesOf (interfacesIn "vh" cfg).ve-vh.ipv4.addresses;
              routes = routesOf (interfacesIn "vh" cfg).ve-vh.ipv4.routes;
              addresses6 = addressesOf (interfacesIn "vh" cfg).ve-vh.ipv6.addresses;
              routes6 = routesOf (interfacesIn "vh" cfg).ve-vh.ipv6.routes;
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
              addresses6 = [
                {
                  address = "fd00:230::2";
                  prefixLength = 64;
                }
              ];
              routes6 = [
                {
                  address = "fd00:1::";
                  prefixLength = 64;
                  via = "fd00:230::1";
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
        # It masquerades IPv6 only where the peer has an IPv6 address.
        testVethEndMasquerade = {
          expr = {
            host = {
              inherit (cfg.networking.nat) internalInterfaces enableIPv6;
            };
            vg = {
              inherit (cfg.networking.namespaces.vg.eval.config.networking.nat) enable enableIPv6 internalInterfaces;
            };
            va = cfg.networking.namespaces.va.eval.config.networking.nat.enable;
          };
          expected = {
            host = {
              internalInterfaces = [ "ve-vh-host" ];
              enableIPv6 = true;
            };
            vg = {
              enable = true;
              enableIPv6 = false;
              internalInterfaces = [ "ve-vg" ];
            };
            va = false;
          };
        };
      };
  }

  # vr (bad host): routes in both families through an end without addresses.
  {
    badModule = {
      networking.veths.vr = {
        vr.routes = [
          "192.168.1.0/24"
          "fd00:1::/64"
        ];
        _host = { };
      };
      networking.namespaces.vr = { };
    };

    tests =
      { bad, ... }:
      {
        # Routes need the peer's address of their family as their gateway.
        # Without it, they would silently be missing.
        testVethEndRoutesNeedPeerAddress = {
          expr = h.failedWith "networking.veths.vr" bad;
          expected = [
            "networking.veths.vr.vr.routes has IPv4 subnets, but the other end of networking.veths.vr has no IPv4 address in `addresses`. The IPv4 routes go through that address, so they aren't added. Add an IPv4 address to the other end's `addresses`."
            "networking.veths.vr.vr.routes has IPv6 subnets, but the other end of networking.veths.vr has no IPv6 address in `addresses`. The IPv6 routes go through that address, so they aren't added. Add an IPv6 address to the other end's `addresses`."
          ];
        };
      };
  }
]
