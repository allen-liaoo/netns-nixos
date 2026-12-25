# VM test of a namespace's firewall, NAT and other netfilter and sysctl
# settings. One machine, with two namespaces in a chain:
#
#   host  ve-gw-host ── ve-gw  [gw]  ve-lan ── ve-lan-in  [lan]
#         10.250.0.1    10.250.0.2   10.251.0.1  10.251.0.2
#
# gw has a firewall, NAT for lan, a user nftables table and proxyARP on
# ve-lan. lan has net.* sysctls, IPv6 turned off and localCommands. The host
# has its own nftables firewall, which must not see any of gw's rules.
{
  pkgs,
  module,
}:
pkgs.testers.runNixOSTest {
  name = "netns-firewall";

  nodes.machine =
    { pkgs, ... }:
    let
      ip = "${pkgs.iproute2}/bin/ip";
      socat = "${pkgs.socat}/bin/socat";
      # Answers each connection with a line, then closes it.
      listener = port: answer: {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${socat} TCP-LISTEN:${toString port},fork,reuseaddr EXEC:${pkgs.writeShellScript "answer" answer}";
      };
    in
    {
      imports = [ module ];

      environment.systemPackages = [ pkgs.socat ];
      networking.nftables.enable = true;
      networking.firewall.allowedTCPPorts = [ 9000 ];
      networking.interfaces.ve-gw-host.ipv4.addresses = [
        {
          address = "10.250.0.1";
          prefixLength = 30;
        }
      ];

      networking.veths = {
        gw = {
          gw.interface = "ve-gw";
          _host.interface = "ve-gw-host";
        };
        # Its addresses in `config`, the rest of ve-lan's config in gw's `config`.
        lan = {
          gw = {
            interface = "ve-lan";
            config.ipv4.addresses = [
              {
                address = "10.251.0.1";
                prefixLength = 30;
              }
            ];
          };
          lan = {
            interface = "ve-lan-in";
            config.ipv4.addresses = [
              {
                address = "10.251.0.2";
                prefixLength = 30;
              }
            ];
          };
        };
      };
      networking.namespaces.gw = {
        config = {
          networking.interfaces.ve-gw.ipv4.addresses = [
            {
              address = "10.250.0.2";
              prefixLength = 30;
            }
          ];
          # A sysctl upstream sets per interface (proxy_arp).
          networking.interfaces.ve-lan.proxyARP = true;
          networking.firewall.allowedTCPPorts = [ 8080 ];
          networking.nat = {
            enable = true;
            internalInterfaces = [ "ve-lan" ];
            externalInterface = "ve-gw";
          };
          networking.nftables.tables.probe = {
            family = "inet";
            content = ''
              chain input {
                type filter hook input priority filter - 10; policy accept;
                tcp dport 8080 counter
              }
            '';
          };
        };
      };

      networking.namespaces.lan = {
        sysctl."net.ipv4.conf.ve-lan-in.arp_ignore" = 1;
        config = {
          networking.defaultGateway = {
            address = "10.251.0.1";
            interface = "ve-lan-in";
          };
          boot.kernel.sysctl."net.ipv4.ip_default_ttl" = 42;
          # Sysctls upstream sets for all interfaces and new ones (disable_ipv6).
          networking.enableIPv6 = false;
          networking.localCommands = "${ip} link set dev ve-lan-in mtu 1400";
        };
      };

      # gw: 8080 is open in its firewall, 8081 isn't.
      systemd.services.open-8080 = listener 8080 "echo open" // {
        networkNamespace = "gw";
      };
      systemd.services.closed-8081 = listener 8081 "echo closed" // {
        networkNamespace = "gw";
      };
      # host: tells the client which address it came from.
      systemd.services.whoami = listener 9000 ''echo "$SOCAT_PEERADDR"'';
    };

  testScript = ''
    def connect(addr: str, port: int, ns: str = "") -> str:
        prefix = f"ip netns exec {ns} " if ns else ""
        return f"{prefix}socat -u TCP:{addr}:{port},connect-timeout=3 STDOUT"


    def sysctl(key: str, ns: str = "") -> str:
        prefix = f"ip netns exec {ns} " if ns else ""
        return machine.succeed(f"{prefix}sysctl -n {key}").strip()


    machine.start()
    for unit in ["netns-gw.target", "netns-lan.target", "open-8080.service", "closed-8081.service", "whoami.service"]:
        machine.wait_for_unit(unit)

    with subtest("gw's firewall opens 8080 and drops 8081"):
        assert machine.wait_until_succeeds(connect("10.250.0.2", 8080)).strip() == "open"
        # 8081 is listening, and reachable from inside gw.
        assert machine.succeed(connect("127.0.0.1", 8081, "gw")).strip() == "closed"
        machine.fail(connect("10.250.0.2", 8081))

    with subtest("gw's user table is loaded and sees traffic"):
        machine.succeed("ip netns exec gw nft list table inet probe | grep -E 'counter packets [1-9]'")

    with subtest("gw NATs lan's traffic to the host"):
        assert sysctl("net.ipv4.conf.all.forwarding", "gw") == "1"
        assert sysctl("net.ipv4.conf.all.forwarding", "lan") == "0"
        # The host has no route back to 10.251.0.0/30: without NAT, this fails.
        peer = machine.wait_until_succeeds(connect("10.250.0.1", 9000, "lan")).strip()
        assert peer == "10.250.0.2", f"host saw lan's traffic from {peer}, not gw's address"

    with subtest("the host is unaffected"):
        assert sysctl("net.ipv4.conf.all.forwarding") == "0"
        ruleset = machine.succeed("nft list ruleset")
        for leaked in ["8080", "masquerade", "table inet probe"]:
            assert leaked not in ruleset, f"{leaked!r} is in the host's ruleset"
        machine.succeed("nft list ruleset | grep -w 9000")

    with subtest("lan's sysctls and localCommands apply in lan only"):
        assert sysctl("net.ipv4.ip_default_ttl", "lan") == "42"
        assert sysctl("net.ipv4.ip_default_ttl") == "64"
        assert sysctl("net.ipv4.conf.ve-lan-in.arp_ignore", "lan") == "1"
        machine.succeed("ip -n lan link show dev ve-lan-in | grep -w 'mtu 1400'")

    with subtest("proxyARP and enableIPv6 apply in their namespace only"):
        assert sysctl("net.ipv4.conf.ve-lan.proxy_arp", "gw") == "1"
        # enableIPv6 = false: existing interfaces, and the veth created after.
        for key in ["all", "default", "ve-lan-in"]:
            assert sysctl(f"net.ipv6.conf.{key}.disable_ipv6", "lan") == "1", f"IPv6 is on for {key} in lan"
        machine.fail("ip -n lan -6 addr show dev ve-lan-in | grep -q inet6")
        assert sysctl("net.ipv6.conf.all.disable_ipv6") == "0", "the host's IPv6 is off"
        assert sysctl("net.ipv6.conf.all.disable_ipv6", "gw") == "0", "gw's IPv6 is off"
  '';
}
