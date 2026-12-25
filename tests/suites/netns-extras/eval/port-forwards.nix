# Port forwards that can't work. Whether forwards carry traffic is the VM
# test's job (tests/suites/netns-extras/vm/port-forwards.nix).
#
# Every group is on the bad host, one namespace per mistake (two for a
# clash between forwards), with a veth to the host unless the mistake is
# about the veth.
{ lib, h }:
let
  addr = a: {
    ipv4.addresses = [
      {
        address = a;
        prefixLength = 30;
      }
    ];
  };
  # A veth from namespace `n` to the host, with interfaces `v` and `v`-h.
  toHost = n: v: {
    ${n}.interface = v;
    _host.interface = "${v}-h";
  };
  # The portForwards messages of namespace `n`.
  messagesOf = n: bad: h.failedWith "networking.namespaces.${n}.portForwards" bad;
  # The messages about forwards of host port `port` that clash.
  clashesOn = port: bad: h.failedWith "Host port ${port} " bad;
in
[
  # The host all the groups below forward from: eth0 is its external
  # interface, and it uses the iptables firewall, so a forward that
  # masquerades (e), or comes from another interface (i) or address (k),
  # fails.
  {
    badModule.networking.nat.externalInterface = "eth0";

    tests =
      { bad, ... }:
      {
        # A forward that can't work leaves no partial configuration behind: no
        # host DNAT, and nothing opened in the namespace's firewall. Only the
        # forwards that work on their own get DNAT: those of g and h, and of
        # j, clash with another forward, but each is correct.
        testBrokenForwardsConfigureNothing = {
          expr = {
            dnat = map (f: f.destination) bad.networking.nat.forwardPorts;
            bFirewall = bad.networking.namespaces.b.eval.config.networking.firewall.interfaces;
          };
          expected = {
            dnat = [
              "10.0.7.2:53"
              "10.0.8.2:53"
              "10.0.10.2:53"
              "10.0.12.2:1012"
              "[fd00:12::2]:1012"
            ];
            bFirewall = { };
          };
        };
      };
  }

  # a: two veths to the host (va1, va2), and no `veth`.
  {
    badModule = {
      networking.veths = {
        va1 = toHost "a" "va1";
        va2 = toHost "a" "va2";
      };
      networking.namespaces.a.portForwards = [ { port = 1001; } ];
    };

    tests =
      { bad, ... }:
      {
        # Without a single veth to the host, the forward has no target.
        testForwardWithoutSingleVethToHostIsReported = {
          expr = messagesOf "a" bad;
          expected = [
            "networking.namespaces.a.portForwards (tcp 1001): set `veth`. The namespace doesn't have exactly one veth with its other end on the host."
          ];
        };
      };
  }

  # b: a forward through a veth that doesn't exist.
  {
    badModule = {
      networking.veths.vb = toHost "b" "vb";
      networking.namespaces.b.portForwards = [
        {
          port = 1002;
          veth = "nope";
        }
      ];
    };

    tests =
      { bad, ... }:
      {
        testForwardThroughUnknownVethIsReported = {
          expr = messagesOf "b" bad;
          expected = [
            "networking.namespaces.b.portForwards (tcp 1002): networking.veths.nope has no end in this namespace."
          ];
        };
      };
  }

  # c: a forward through a veth to another namespace (cp), not the host.
  {
    badModule = {
      networking.veths.vc = {
        c.interface = "vc";
        cp.interface = "vc-in";
      };
      networking.namespaces.cp = { };
      networking.namespaces.c.portForwards = [
        {
          port = 1003;
          veth = "vc";
        }
      ];
    };

    tests =
      { bad, ... }:
      {
        testForwardThroughVethToAnotherNamespaceIsReported = {
          expr = messagesOf "c" bad;
          expected = [
            "networking.namespaces.c.portForwards (tcp 1003): networking.veths.vc's other end is in namespace cp, not on the host."
          ];
        };
      };
  }

  # d: no address in the namespace to DNAT to.
  {
    badModule = {
      networking.veths.vd = toHost "d" "vd";
      networking.namespaces.d.portForwards = [ { port = 1004; } ];
    };

    tests =
      { bad, ... }:
      {
        testForwardWithoutAddressIsReported = {
          expr = messagesOf "d" bad;
          expected = [
            "networking.namespaces.d.portForwards (tcp 1004): networking.veths.vd.d needs an IP address, in its `config` or in networking.namespaces.<n>.config.networking.interfaces.vd. It's the DNAT target."
          ];
        };
      };
  }

  # e: masquerading, on a host without nftables.
  {
    badModule = {
      networking.veths.ve = toHost "e" "ve";
      networking.namespaces.e = {
        config.networking.interfaces.ve = addr "10.0.6.2";
        portForwards = [ { port = 1005; } ];
      };
    };

    tests =
      { bad, ... }:
      {
        testMasqueradingForwardNeedsNftables = {
          expr = messagesOf "e" bad;
          expected = [
            "networking.namespaces.e.portForwards (tcp 1005): `masquerade` needs networking.nftables.enable on the host. Set it, or set `masquerade = false` and route replies to the clients in the namespace's config."
          ];
        };
      };
  }

  # g, h: both forward udp 2000, otherwise correctly. g's address is set in
  # networking.veths.vg.g.config, h's in its namespace's config.
  {
    badModule = {
      networking.veths = {
        vg = lib.recursiveUpdate (toHost "g" "vg") { g.config = addr "10.0.7.2"; };
        vh = toHost "h" "vh";
      };
      networking.namespaces = {
        g.portForwards = [
          {
            proto = "udp";
            port = 53;
            hostPort = 2000;
            masquerade = false;
          }
        ];
        h = {
          config.networking.interfaces.vh = addr "10.0.8.2";
          portForwards = [
            {
              proto = "udp";
              port = 53;
              hostPort = 2000;
              masquerade = false;
            }
          ];
        };
      };
    };

    tests =
      { bad, ... }:
      {
        # Two forwards of one host port would each catch the other's traffic.
        # Each forward is correct on its own, so neither is reported alone.
        testHostPortForwardedTwiceIsReported = {
          expr = {
            clashes = clashesOn "udp 2000" bad;
            g = messagesOf "g" bad;
            h = messagesOf "h" bad;
          };
          expected = {
            clashes = [
              "Host port udp 2000 on eth0 is forwarded more than once over IPv4, in the portForwards of namespaces g, h. Give each a different `hostAddress`, or use different ports."
            ];
            g = [ ];
            h = [ ];
          };
        };
      };
  }

  # i: a forward from another interface than the external one.
  {
    badModule = {
      networking.veths.vi = toHost "i" "vi";
      networking.namespaces.i = {
        config.networking.interfaces.vi = addr "10.0.9.2";
        portForwards = [
          {
            port = 1009;
            hostInterface = "eth1";
            masquerade = false;
          }
        ];
      };
    };

    tests =
      { bad, ... }:
      {
        testForwardFromAnotherInterfaceNeedsNftables = {
          expr = messagesOf "i" bad;
          expected = [
            "networking.namespaces.i.portForwards (tcp 1009): a `hostInterface`, `hostAddress` or `hostAddress6` other than networking.nat.externalInterface, networking.nat.externalIP and networking.nat.externalIPv6 needs networking.nftables.enable on the host."
          ];
        };
      };
  }

  # j, k: both forward udp 2001 on eth0, k from one address and j from any,
  # so the address doesn't tell them apart.
  {
    badModule = {
      networking.veths = {
        vj = toHost "j" "vj";
        vk = toHost "k" "vk";
      };
      networking.namespaces = {
        j = {
          config.networking.interfaces.vj = addr "10.0.10.2";
          portForwards = [
            {
              proto = "udp";
              port = 53;
              hostPort = 2001;
              masquerade = false;
            }
          ];
        };
        k = {
          config.networking.interfaces.vk = addr "10.0.11.2";
          portForwards = [
            {
              proto = "udp";
              port = 53;
              hostPort = 2001;
              hostAddress = "192.0.2.1";
              masquerade = false;
            }
          ];
        };
      };
    };

    tests =
      { bad, ... }:
      {
        # A forward from any address also catches the traffic to the one
        # address. k's hostAddress also needs nftables on this host.
        testHostAddressDoesntSeparateForwardsFromAnyAddress = {
          expr = {
            clashes = clashesOn "udp 2001" bad;
            j = messagesOf "j" bad;
            k = messagesOf "k" bad;
          };
          expected = {
            clashes = [
              "Host port udp 2001 on eth0 is forwarded more than once over IPv4, in the portForwards of namespaces j, k. Give each a different `hostAddress`, or use different ports."
            ];
            j = [ ];
            k = [
              "networking.namespaces.k.portForwards (udp 2001): a `hostInterface`, `hostAddress` or `hostAddress6` other than networking.nat.externalInterface, networking.nat.externalIP and networking.nat.externalIPv6 needs networking.nftables.enable on the host."
            ];
          };
        };
      };
  }

  # l: a correct forward over IPv4 and IPv6, since vl has an address in each
  # family.
  {
    badModule = {
      networking.veths.vl = toHost "l" "vl";
      networking.namespaces.l = {
        config.networking.interfaces.vl = lib.recursiveUpdate (addr "10.0.12.2") {
          ipv6.addresses = [
            {
              address = "fd00:12::2";
              prefixLength = 64;
            }
          ];
        };
        portForwards = [
          {
            port = 1012;
            masquerade = false;
          }
        ];
      };
    };

    tests =
      { bad, ... }:
      {
        # The host forwards the IPv6 traffic it redirects, so a forward over
        # IPv6 turns on IPv6 NAT, which turns on IPv6 forwarding.
        testIPv6ForwardTurnsOnIPv6Nat = {
          expr = {
            inherit (bad.networking.nat) enableIPv6;
            messages = messagesOf "l" bad;
          };
          expected = {
            enableIPv6 = true;
            messages = [ ];
          };
        };
      };
  }
]
