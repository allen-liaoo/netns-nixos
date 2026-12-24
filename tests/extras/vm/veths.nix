# VM test of the extras' options on networking.veths ends (address, routes,
# masquerade). out and direct reach a client on the LAN through the host;
# app reaches the host through gw:
#
#   client ── eth1 [machine] ve-out-host    ── ve-out    [out]     host masquerades
#                            10.240.0.1        10.240.0.2
#                            ve-direct-host ── ve-direct [direct]  no masquerading
#                            10.241.0.1        10.241.0.2
#                            ve-up-host     ── ve-up     [gw] ve-gw ── ve-app [app]
#                            10.243.0.1        10.243.0.2  10.242.0.1  10.242.0.2
#                                                          gw masquerades
#
# The client and the host answer each connection with the address it came
# from.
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
  name = "netns-extras-veths";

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

      environment.systemPackages = [ pkgs.socat ];
      virtualisation.vlans = [ 1 ];
      networking.firewall.interfaces.ve-up-host.allowedTCPPorts = [ 7001 ];
      systemd.services.whoami = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = whoami pkgs 7001;
      };

      networking.namespaces = {
        out = { };
        direct = { };
        gw = { };
        app = { };
      };
      networking.veths = {
        out = {
          out = {
            interface = "ve-out";
            address = "10.240.0.2/30";
            routes = [ "192.168.1.0/24" ];
          };
          _host = {
            interface = "ve-out-host";
            address = "10.240.0.1/30";
            masquerade = true;
          };
        };
        # Its traffic is forwarded because out's masquerading turns on the
        # host's forwarding (networking.nat).
        direct = {
          direct = {
            interface = "ve-direct";
            address = "10.241.0.2/30";
            routes = [ "192.168.1.0/24" ];
          };
          _host = {
            interface = "ve-direct-host";
            address = "10.241.0.1/30";
          };
        };
        up = {
          gw = {
            interface = "ve-up";
            address = "10.243.0.2/30";
          };
          _host = {
            interface = "ve-up-host";
            address = "10.243.0.1/30";
          };
        };
        gw = {
          app = {
            interface = "ve-app";
            address = "10.242.0.2/30";
            routes = [ "0.0.0.0/0" ];
          };
          gw = {
            interface = "ve-gw";
            address = "10.242.0.1/30";
            masquerade = true;
          };
        };
      };
    };

  testScript =
    { nodes, ... }:
    ''
      host_ip = "${nodes.machine.networking.primaryIPAddress}"
      client_ip = "${nodes.client.networking.primaryIPAddress}"


      def whoami(ns: str, addr: str, port: int) -> str:
          return machine.succeed(f"ip netns exec {ns} socat -u TCP:{addr}:{port},connect-timeout=3 STDOUT").strip()


      start_all()
      for ns in ["out", "direct", "gw", "app"]:
          machine.wait_for_unit(f"netns-{ns}.target")
      machine.wait_for_unit("whoami.service")
      client.wait_for_unit("whoami.service")

      with subtest("an end reaches its peer's address"):
          machine.succeed("ip netns exec out ping -c 1 -W 3 10.240.0.1")

      with subtest("traffic masqueraded by the host reaches the LAN with the host's address"):
          peer = whoami("out", client_ip, 7000)
          assert peer == host_ip, f"the client saw {peer}, not the host ({host_ip})"

      with subtest("traffic that isn't masqueraded keeps the namespace's address"):
          client.succeed(f"ip route add 10.241.0.0/30 via {host_ip}")
          peer = whoami("direct", client_ip, 7000)
          assert peer == "10.241.0.2", f"the client saw {peer}, not direct (10.241.0.2)"

      with subtest("a namespace masquerades traffic from another namespace, through its default route there"):
          # The host has no route to app's veth, so only gw's masquerading
          # brings the replies back.
          peer = whoami("app", "10.243.0.1", 7001)
          assert peer == "10.243.0.2", f"the host saw {peer}, not gw (10.243.0.2)"

      with subtest("a namespace reaches only the subnets in routes"):
          machine.fail("ip netns exec out ip route get 1.1.1.1")
    '';
}
