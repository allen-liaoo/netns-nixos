# Port forwards that can't work. Whether forwards carry traffic is the VM
# test's job (tests/suites/netns-extras/vm/port-forwards.nix).
#
# One namespace per mistake. The host uses the iptables firewall, so the
# masquerading forward (e) fails too, and so do forwards from another
# interface (i) or address (k). The others don't masquerade. l forwards
# over IPv4 and IPv6, correctly.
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
in
{
  badModule = {
    networking.nat.externalInterface = "eth0";
    networking.veths = {
      va1 = toHost "a" "va1";
      va2 = toHost "a" "va2";
      vb = toHost "b" "vb";
      vd = toHost "d" "vd";
      ve = toHost "e" "ve";
      vg = lib.recursiveUpdate (toHost "g" "vg") { g.config = addr "10.0.7.2"; };
      vh = toHost "h" "vh";
      vi = toHost "i" "vi";
      vj = toHost "j" "vj";
      vk = toHost "k" "vk";
      vl = toHost "l" "vl";
      # A veth to another namespace, not the host.
      vc = {
        c.interface = "vc";
        a.interface = "vc-in";
      };
    };
    networking.namespaces = {
      # Two veths to the host, and no `veth`.
      a = {
        portForwards = [ { port = 1001; } ];
      };
      b = {
        portForwards = [
          {
            port = 1002;
            veth = "nope";
          }
        ];
      };
      # A veth to another namespace, not the host.
      c = {
        portForwards = [
          {
            port = 1003;
            veth = "vc";
          }
        ];
      };
      # No address in the namespace to DNAT to.
      d = {
        portForwards = [ { port = 1004; } ];
      };
      # Masquerading, on a host without nftables.
      e = {
        config.networking.interfaces.ve = addr "10.0.6.2";
        portForwards = [ { port = 1005; } ];
      };
      # g and h both forward udp 2000, otherwise correctly. g's address is
      # set in networking.veths.vg.g.config.
      g = {
        portForwards = [
          {
            proto = "udp";
            port = 53;
            hostPort = 2000;
            masquerade = false;
          }
        ];
      };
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
      # From another interface than the external one.
      i = {
        config.networking.interfaces.vi = addr "10.0.9.2";
        portForwards = [
          {
            port = 1009;
            hostInterface = "eth1";
            masquerade = false;
          }
        ];
      };
      # j and k both forward udp 2001 on eth0, one from any address: the
      # address doesn't tell them apart.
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
      # Over IPv4 and IPv6: vl has an address in each family.
      l = {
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
  };

  tests =
    { bad, ... }:
    {
      # Each mistake gets its own message, naming the forward and what to
      # set. Without them, the forward is silently missing.
      testBrokenForwardsAreReported = {
        # Only portForwards' messages: the other pieces share this host.
        expr = lib.sort lib.lessThan (lib.filter (lib.hasInfix "portForwards") (h.failedAssertions bad));
        expected = lib.sort lib.lessThan [
          "networking.namespaces.a.portForwards (tcp 1001): set `veth`. The namespace doesn't have exactly one veth with its other end on the host."
          "networking.namespaces.b.portForwards (tcp 1002): networking.veths.nope has no end in this namespace."
          "networking.namespaces.c.portForwards (tcp 1003): networking.veths.vc's other end is in namespace a, not on the host."
          "networking.namespaces.d.portForwards (tcp 1004): networking.veths.vd.d needs an IP address, in its `config` or in networking.namespaces.<n>.config.networking.interfaces.vd. It's the DNAT target."
          "networking.namespaces.e.portForwards (tcp 1005): `masquerade` needs networking.nftables.enable on the host. Set it, or set `masquerade = false` and route replies to the clients in the namespace's config."
          "Host port udp 2000 on eth0 is forwarded more than once over IPv4, in the portForwards of namespaces g, h. Give each a different `hostAddress`, or use different ports."
          "networking.namespaces.i.portForwards (tcp 1009): a `hostInterface`, `hostAddress` or `hostAddress6` other than networking.nat.externalInterface, networking.nat.externalIP and networking.nat.externalIPv6 needs networking.nftables.enable on the host."
          "networking.namespaces.k.portForwards (udp 2001): a `hostInterface`, `hostAddress` or `hostAddress6` other than networking.nat.externalInterface, networking.nat.externalIP and networking.nat.externalIPv6 needs networking.nftables.enable on the host."
          "Host port udp 2001 on eth0 is forwarded more than once over IPv4, in the portForwards of namespaces j, k. Give each a different `hostAddress`, or use different ports."
        ];
      };

      # A forward that can't work leaves no partial configuration behind: no
      # host DNAT, and nothing opened in the namespace's firewall.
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

      # The host forwards the IPv6 traffic it redirects, so a forward over
      # IPv6 turns on IPv6 NAT, which turns on IPv6 forwarding.
      testIPv6ForwardTurnsOnIPv6Nat = {
        expr = bad.networking.nat.enableIPv6;
        expected = true;
      };
    };
}
