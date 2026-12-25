# VM test of networking.namespaces.<name>.portForwards. A client on the LAN
# connects to the host, which forwards into the namespaces vpn and bare.
# eth1 is the external interface; bare also has forwards on eth2, a second
# network to the client, where the host has two addresses of its own:
#
#   client ── eth1 [machine] ve-vpn-host ── ve-vpn   [vpn]  ve-tun ── ve-tun-in  [sink]
#          ── eth2 192.168.2.10, .11
#                            10.250.0.1     10.250.0.2      10.252.0.1  10.252.0.2
#                            ve-bare-host ── ve-bare [bare]
#                            10.253.0.1      10.253.0.2
#                            fd00:253::1     fd00:253::2
#                            ve-peer-host ── ve-peer [peer]
#                            10.254.0.1      10.254.0.2
#
# vpn's default route goes to sink, which drops everything it doesn't answer
# itself: a stand-in for a VPN tunnel. vpn routes the LAN and peer back over
# ve-vpn in its config. bare has no route to the LAN at all. peer's default
# route is the host, so it reaches vpn's address directly, without a
# forward. Each listener answers with the address the connection came from.
{
  pkgs,
  module,
}:
pkgs.testers.runNixOSTest {
  name = "netns-extras-port-forwards";

  nodes.client =
    { pkgs, ... }:
    {
      virtualisation.vlans = [
        1
        2
      ];
      environment.systemPackages = [ pkgs.socat ];
    };

  nodes.machine =
    { lib, pkgs, ... }:
    let
      socat = "${pkgs.socat}/bin/socat";
      answer = pkgs.writeShellScript "whoami" ''echo "$SOCAT_PEERADDR"'';
      whoami = ns: port: {
        wantedBy = [ "multi-user.target" ];
        networkNamespace = ns;
        serviceConfig.ExecStart = "${socat} TCP-LISTEN:${toString port},fork,reuseaddr EXEC:${answer}";
      };
      # The same for UDP: answers each datagram, to its sender.
      whoamiUdp = ns: port: {
        wantedBy = [ "multi-user.target" ];
        networkNamespace = ns;
        serviceConfig.ExecStart = "${socat} UDP4-RECVFROM:${toString port},fork EXEC:${answer}";
      };
      addr = a: {
        ipv4.addresses = [
          {
            address = a;
            prefixLength = 30;
          }
        ];
      };
      # An IPv4 and an IPv6 address.
      addr6 = a: a6: addr a // {
        ipv6.addresses = [
          {
            address = a6;
            prefixLength = 64;
          }
        ];
      };
    in
    {
      imports = [ module ];

      environment.systemPackages = [ pkgs.socat ];
      networking.nftables.enable = true;
      networking.nat.externalInterface = "eth1";
      virtualisation.vlans = [
        1
        2
      ];
      networking.interfaces.eth2.ipv4.addresses =
        map
          (address: {
            inherit address;
            prefixLength = 24;
          })
          [
            "192.168.2.10"
            "192.168.2.11"
          ];

      # The host ends' addresses in `config`.
      networking.veths = {
        vpn = {
          vpn.interface = "ve-vpn";
          _host = {
            interface = "ve-vpn-host";
            config = addr "10.250.0.1";
          };
        };
        tun = {
          vpn.interface = "ve-tun";
          sink.interface = "ve-tun-in";
        };
        bare = {
          bare.interface = "ve-bare";
          _host = {
            interface = "ve-bare-host";
            config = addr6 "10.253.0.1" "fd00:253::1";
          };
        };
        peer = {
          peer.interface = "ve-peer";
          _host = {
            interface = "ve-peer-host";
            config = addr "10.254.0.1";
          };
        };
      };

      networking.namespaces.vpn = {
        portForwards = [
          # Not masqueraded, and routed back by vpn's config: the service
          # sees the client.
          {
            port = 8080;
            masquerade = false;
          }
          # Masqueraded: the service sees the host's end of the veth.
          {
            port = 8081;
            hostPort = 9081;
          }
          # The same over UDP, which has no handshake: a reply that takes the
          # default route is lost without an error.
          {
            proto = "udp";
            port = 5353;
            hostPort = 9053;
          }
        ];
        config = {
          networking.interfaces.ve-vpn = lib.recursiveUpdate (addr "10.250.0.2") {
            ipv4.routes = [
              {
                address = "192.168.1.0";
                prefixLength = 24;
                via = "10.250.0.1";
              }
              {
                address = "10.254.0.0";
                prefixLength = 30;
                via = "10.250.0.1";
              }
            ];
          };
          networking.interfaces.ve-tun = addr "10.252.0.1";
          networking.defaultGateway = {
            address = "10.252.0.2";
            interface = "ve-tun";
          };
        };
      };

      # Forwards to the same service, from eth1 and eth2, some masqueraded.
      networking.namespaces.bare = {
        portForwards = [
          {
            port = 8082;
            hostPort = 9082;
            masquerade = false;
          }
          {
            port = 8082;
            hostPort = 9083;
            masquerade = true;
          }
          # The same host port as the first, on another interface, and
          # masqueraded.
          {
            port = 8082;
            hostPort = 9082;
            hostInterface = "eth2";
            masquerade = true;
          }
          # On one of eth2's addresses only.
          {
            port = 8082;
            hostPort = 9085;
            hostInterface = "eth2";
            hostAddress = "192.168.2.10";
            masquerade = true;
          }
          # Over IPv6 too, since ve-bare has an IPv6 address; whoami6-8086
          # listens on IPv6.
          {
            port = 8086;
            hostPort = 9086;
          }
        ];
        config.networking.interfaces.ve-bare = addr6 "10.253.0.2" "fd00:253::2";
      };

      networking.namespaces.sink.config.networking.interfaces.ve-tun-in = addr "10.252.0.2";

      networking.namespaces.peer = {
        config = {
          networking.interfaces.ve-peer = addr "10.254.0.2";
          networking.defaultGateway = {
            address = "10.254.0.1";
            interface = "ve-peer";
          };
        };
      };

      systemd.services.whoami-8080 = whoami "vpn" 8080;
      systemd.services.whoami-8081 = whoami "vpn" 8081;
      systemd.services.whoami-8082 = whoami "bare" 8082;
      systemd.services.whoami6-8086 = {
        wantedBy = [ "multi-user.target" ];
        networkNamespace = "bare";
        serviceConfig.ExecStart = "${socat} TCP6-LISTEN:8086,fork,reuseaddr EXEC:${answer}";
      };
      systemd.services.whoami-udp-5353 = whoamiUdp "vpn" 5353;
    };

  testScript =
    { nodes, ... }:
    ''
      import ipaddress

      host_ip = "${nodes.machine.networking.primaryIPAddress}"
      host_ip6 = "${nodes.machine.networking.primaryIPv6Address}"
      client_ip = "${nodes.client.networking.primaryIPAddress}"


      def connect(addr: str, port: int, ns: str = "") -> str:
          prefix = f"ip netns exec {ns} " if ns else ""
          return f"{prefix}socat -u TCP:{addr}:{port},connect-timeout=3 STDOUT"


      start_all()
      for unit in ["netns-vpn.target", "netns-bare.target", "netns-sink.target", "netns-peer.target", "whoami-8080.service", "whoami-8081.service", "whoami-8082.service", "whoami6-8086.service", "whoami-udp-5353.service"]:
          machine.wait_for_unit(unit)
      client.wait_for_unit("multi-user.target")

      with subtest("a forward that isn't masqueraded, routed back by the namespace, shows the client's address"):
          peer = client.wait_until_succeeds(connect(host_ip, 8080)).strip()
          assert peer == client_ip, f"the service saw {peer}, not the client ({client_ip})"

      with subtest("a connection to the forward's target that doesn't come in by the external interface keeps its address"):
          # peer reaches vpn's service through the host, without the forward.
          peer = machine.succeed(connect("10.250.0.2", 8080, "peer")).strip()
          assert peer == "10.254.0.2", f"the service saw {peer}, not peer (10.254.0.2)"

      with subtest("a masqueraded forward comes back over the veth despite the default route"):
          peer = client.succeed(connect(host_ip, 9081)).strip()
          assert peer == "10.250.0.1", f"the service saw {peer}, not 10.250.0.1"

      with subtest("without masquerading or a route back to the client, the forward fails"):
          client.fail(connect(host_ip, 9082))

      with subtest("a masqueraded UDP forward answers, over the veth despite the default route"):
          # -T: give up after 3 s without a reply, which socat doesn't treat
          # as an error, so check what came back. socat's UDP fork mode can
          # answer one datagram more than once: every answer must name the
          # host's end of the veth.
          peers = set(client.succeed(f"echo ping | socat -T3 - UDP4:{host_ip}:9053").split())
          assert peers == {"10.250.0.1"}, f"the UDP service answered {peers or 'nothing'}, not only from 10.250.0.1"

      with subtest("masquerading is per forward: the same service works through the other one"):
          peer = client.succeed(connect(host_ip, 9083)).strip()
          assert peer == "10.253.0.1", f"the service saw {peer}, not 10.253.0.1"

      with subtest("a host port is forwarded per interface, and masqueraded per interface"):
          # On eth1, 9082 isn't masqueraded and fails (above). On eth2 it is.
          peer = client.succeed(connect("192.168.2.11", 9082)).strip()
          assert peer == "10.253.0.1", f"the service saw {peer}, not 10.253.0.1"

      with subtest("a forward with a host address answers on that address only"):
          peer = client.succeed(connect("192.168.2.10", 9085)).strip()
          assert peer == "10.253.0.1", f"the service saw {peer}, not 10.253.0.1"
          client.fail(connect("192.168.2.11", 9085))
          client.fail(connect(host_ip, 9085))

      with subtest("a forward over IPv6 reaches the namespace's IPv6 address, masqueraded"):
          # Until duplicate address detection is done, the new IPv6 addresses
          # can't be used yet.
          peer = client.wait_until_succeeds(
              f"socat -u TCP6:[{host_ip6}]:9086,connect-timeout=3 STDOUT", timeout=30
          ).strip().strip("[]")
          # socat writes IPv6 addresses in full.
          assert ipaddress.ip_address(peer) == ipaddress.ip_address("fd00:253::1"), f"the service saw {peer}, not fd00:253::1"

      with subtest("the ports are open on the veth only, not on the default route's interface"):
          machine.succeed("ip netns exec sink ping -c 1 -W 3 10.252.0.1")
          machine.fail(connect("10.252.0.1", 8080, "sink"))
          assert machine.succeed(connect("127.0.0.1", 8080, "vpn")).strip() == "127.0.0.1"
    '';
}
