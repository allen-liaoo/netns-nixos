# VM test of a socket unit in a namespace (systemd.sockets.<name>.networkNamespace):
#   - at boot, the socket listens in the namespace, not on the host, and the
#     service it activates runs in the namespace too;
#   - it stops with the namespace's firewall (requireFirewall);
#   - it stops with the namespace, and listens again in the new one.
{
  pkgs,
  module,
}:
pkgs.testers.runNixOSTest {
  name = "netns-sockets";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ module ];

      environment.systemPackages = [ pkgs.socat ];
      networking.interfaces.ve-vpn-host.ipv4.addresses = [
        {
          address = "10.250.0.1";
          prefixLength = 30;
        }
      ];

      networking.veths.vpn = {
        vpn.interface = "ve-vpn";
        _host.interface = "ve-vpn-host";
      };
      networking.namespaces.vpn = {
        config = {
          networking.interfaces.ve-vpn.ipv4.addresses = [
            {
              address = "10.250.0.2";
              prefixLength = 30;
            }
          ];
          networking.firewall.allowedTCPPorts = [ 8080 ];
        };
      };

      # Answers each connection with the namespace it runs in.
      systemd.sockets.whereami = {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "8080" ];
        socketConfig.Accept = true;
        networkNamespace = "vpn";
      };
      systemd.services."whereami@" = {
        script = "${pkgs.iproute2}/bin/ip netns identify $$";
        serviceConfig = {
          StandardInput = "socket";
          StandardOutput = "socket";
        };
        networkNamespace = "vpn";
      };
    };

  testScript = ''
    def connect(addr: str, port: int) -> str:
        return f"socat -u TCP:{addr}:{port},connect-timeout=3 STDOUT"


    def state(unit: str) -> str:
        return machine.succeed(f"systemctl is-active {unit} || true").strip()


    def listening() -> None:
        machine.wait_for_unit("whereami.socket")
        answer = machine.wait_until_succeeds(connect("10.250.0.2", 8080)).strip()
        assert answer == "vpn", f"the activated service runs in {answer!r}, not vpn"


    machine.start()
    machine.wait_for_unit("netns-vpn.target")

    with subtest("the socket listens in the namespace, and its service runs there"):
        listening()
        machine.succeed("ip netns exec vpn ss -Hltn sport = :8080 | grep -q 8080")
        machine.fail("ss -Hltn sport = :8080 | grep -q 8080")
        machine.fail(connect("127.0.0.1", 8080))

    with subtest("requireFirewall: the socket stops with the namespace's firewall"):
        machine.succeed("systemctl stop netns-vpn-nftables.service")
        assert state("whereami.socket") != "active", "the socket kept listening without the firewall"
        machine.succeed("systemctl start whereami.socket")
        assert state("netns-vpn-nftables.service") == "active", "starting the socket didn't start the firewall"
        listening()

    with subtest("the socket stops with the namespace and listens again in the new one"):
        machine.succeed("systemctl stop netns@vpn.service")
        assert state("whereami.socket") != "active", "the socket kept listening without its namespace"
        machine.succeed("systemctl start netns-vpn.target whereami.socket")
        listening()
  '';
}
