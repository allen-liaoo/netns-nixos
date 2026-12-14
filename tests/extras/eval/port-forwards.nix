# Port forwards that can't work. Whether forwards carry traffic is the VM
# test's job (tests/extras/vm/port-forwards.nix).
#
# One namespace per mistake. The host uses the iptables firewall, so the
# masquerading forward (e) fails too. g and h don't masquerade.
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
in
{
  badModule = {
    networking.nat.externalInterface = "eth0";
    networking.namespaces = {
      # Two veths to the host, and no `veth`.
      a = {
        veths.va1.peer.name = "va1-h";
        veths.va2.peer.name = "va2-h";
        portForwards = [ { port = 1001; } ];
      };
      b = {
        veths.vb.peer.name = "vb-h";
        portForwards = [
          {
            port = 1002;
            veth = "nope";
          }
        ];
      };
      # A veth to another namespace, not the host.
      c = {
        veths.vc.peer = {
          name = "vc-in";
          namespace = "a";
        };
        portForwards = [
          {
            port = 1003;
            veth = "vc";
          }
        ];
      };
      # No address in the namespace to DNAT to.
      d = {
        veths.vd.peer.name = "vd-h";
        portForwards = [ { port = 1004; } ];
      };
      # Masquerading, on a host without nftables.
      e = {
        veths.ve.peer.name = "ve-h";
        config.networking.interfaces.ve = addr "10.0.6.2";
        portForwards = [ { port = 1005; } ];
      };
      # g and h both forward udp 2000, otherwise correctly.
      g = {
        veths.vg.peer.name = "vg-h";
        config.networking.interfaces.vg = addr "10.0.7.2";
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
        veths.vh.peer.name = "vh-h";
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
      # Each mistake gets its own message, naming the forward and what to
      # set. Without them, the forward is silently missing.
      testBrokenForwardsAreReported = {
        expr = lib.sort lib.lessThan (h.failedAssertions bad);
        expected = lib.sort lib.lessThan [
          "networking.namespaces.a.portForwards (tcp 1001): set `veth`. The namespace doesn't have exactly one veth with its peer on the host."
          "networking.namespaces.b.portForwards (tcp 1002): nope isn't in networking.namespaces.<n>.veths."
          "networking.namespaces.c.portForwards (tcp 1003): vc's peer is in namespace a, not on the host."
          "networking.namespaces.d.portForwards (tcp 1004): vd needs an IPv4 address in networking.namespaces.<n>.config.networking.interfaces.vd, the DNAT target."
          "networking.namespaces.e.portForwards (tcp 1005): `masquerade` needs networking.nftables.enable on the host. Set it, or set `masquerade = false` and route replies to the clients in the namespace's config."
          "Host port udp 2000 is forwarded more than once, in the portForwards of namespaces g, h."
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
          ];
          bFirewall = { };
        };
      };
    };
}
