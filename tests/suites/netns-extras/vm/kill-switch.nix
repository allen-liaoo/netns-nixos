# VM test of networking.namespaces.<name>.killSwitch. ks's kill switch lets
# new connections out only through ve-tun, a stand-in for a VPN tunnel to
# tun, and to the LAN (allowedEgress) through the host:
#
#   client ── eth1 [machine] ve-ks ── ve-ks  [ks]  ve-tun ── ve-tun  [tun]
#                            10.240.0.1  10.240.0.2  10.252.0.1  10.252.0.2
#                            10.99.0.1 (lo)
#
# ks's default route goes through tun. The client, the host, ks and tun
# answer each connection with the address it came from.
{
  pkgs,
  module,
}:
let
  whoami =
    pkgs: port:
    "${pkgs.socat}/bin/socat TCP-LISTEN:${toString port},fork,reuseaddr EXEC:${pkgs.writeShellScript "whoami" ''echo "$SOCAT_PEERADDR"''}";
in
pkgs.testers.runNixOSTest {
  name = "netns-extras-kill-switch";

  nodes.client =
    { pkgs, ... }:
    {
      virtualisation.vlans = [ 1 ];
      networking.firewall.allowedTCPPorts = [ 7000 ];
      systemd.services.whoami = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = whoami pkgs 7000;
      };
    };

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ module ];

      environment.systemPackages = [
        pkgs.socat
        pkgs.nftables
      ];
      virtualisation.vlans = [ 1 ];
      # An address the host has only on lo, which ks reaches only through a
      # default route over ve-ks.
      networking.interfaces.lo.ipv4.addresses = [
        {
          address = "10.99.0.1";
          prefixLength = 32;
        }
      ];
      networking.firewall.interfaces.ve-ks.allowedTCPPorts = [ 7001 ];
      systemd.services.whoami = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = whoami pkgs 7001;
      };

      networking.veths = {
        ks = {
          ks = {
            addresses = [ "10.240.0.2/30" ];
            routes = [ "192.168.1.0/24" ];
          };
          _host = {
            addresses = [ "10.240.0.1/30" ];
            masquerade = true;
          };
        };
        tun = {
          ks = {
            addresses = [ "10.252.0.1/30" ];
            routes = [ "0.0.0.0/0" ];
          };
          tun.addresses = [ "10.252.0.2/30" ];
        };
      };

      networking.namespaces.ks = {
        killSwitch = {
          interfaces = [ "ve-tun" ];
          allowedEgress = [ "192.168.1.0/24" ];
        };
        config.networking.firewall.interfaces.ve-ks.allowedTCPPorts = [ 7003 ];
      };
      networking.namespaces.tun.config.networking.firewall.allowedTCPPorts = [ 7002 ];

      systemd.services.whoami-ks = {
        wantedBy = [ "multi-user.target" ];
        networkNamespace = "ks";
        serviceConfig.ExecStart = whoami pkgs 7003;
      };
      systemd.services.whoami-tun = {
        wantedBy = [ "multi-user.target" ];
        networkNamespace = "tun";
        serviceConfig.ExecStart = whoami pkgs 7002;
      };
    };

  testScript =
    { nodes, ... }:
    ''
      host_ip = "${nodes.machine.networking.primaryIPAddress}"
      client_ip = "${nodes.client.networking.primaryIPAddress}"


      def connect(addr: str, port: int, ns: str = "") -> str:
          prefix = f"ip netns exec {ns} " if ns else ""
          return f"{prefix}socat -u TCP:{addr}:{port},connect-timeout=3 STDOUT"


      start_all()
      for unit in ["netns-ks.target", "netns-tun.target", "whoami.service", "whoami-ks.service", "whoami-tun.service"]:
          machine.wait_for_unit(unit)
      client.wait_for_unit("whoami.service")

      with subtest("new connections leave through the kill switch's interface"):
          peer = machine.succeed(connect("10.252.0.2", 7002, "ks")).strip()
          assert peer == "10.252.0.1", f"tun saw {peer}, not ks (10.252.0.1)"

      with subtest("new connections through another interface are dropped"):
          machine.fail(connect("10.240.0.1", 7001, "ks"))

      with subtest("allowedEgress lets new connections reach its subnets through another interface"):
          peer = machine.succeed(connect(client_ip, 7000, "ks")).strip()
          assert peer == host_ip, f"the client saw {peer}, not the host ({host_ip})"

      with subtest("replies to connections that came in leave through any interface"):
          peer = machine.succeed(connect("10.240.0.2", 7003)).strip()
          assert peer == "10.240.0.1", f"ks saw {peer}, not the host (10.240.0.1)"

      with subtest("a default route through another interface leaks nothing"):
          machine.succeed("ip -n ks route replace default via 10.240.0.1 dev ve-ks")
          machine.fail(connect("10.99.0.1", 7001, "ks"))
          # The table alone blocked it: without the table, the connection
          # goes through.
          machine.succeed("ip netns exec ks nft delete table inet kill-switch")
          peer = machine.succeed(connect("10.99.0.1", 7001, "ks")).strip()
          assert peer == "10.240.0.2", f"the host saw {peer}, not ks (10.240.0.2)"
    '';
}
