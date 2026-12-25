# VM test of examples/vpn-tunnel, with stand-ins for what the example leaves
# to you: a VPN server, a LAN client and a NAS.
#
#   client 192.168.1.1 ─┐
#   nas 192.168.1.10 ───┴─ eth1 192.168.1.2 [machine] eth2 ── vpn 192.168.2.4
#                                                                10.64.0.1 (wg0)
#
# machine's WireGuard key, peer and LAN interface replace the example's
# placeholders. vpn, the client and the NAS answer each connection on port
# 7000 with the address it came from, so the internet is vpn's address on
# eth1, reached through the tunnel.
{
  pkgs,
  module,
}:
let
  keys = import "${pkgs.path}/nixos/tests/wireguard/snakeoil-keys.nix";
  whoami =
    pkgs:
    "${pkgs.socat}/bin/socat TCP-LISTEN:7000,fork,reuseaddr EXEC:${pkgs.writeShellScript "whoami" ''echo "$SOCAT_PEERADDR"''}";
  whoamiService = pkgs: {
    wantedBy = [ "multi-user.target" ];
    serviceConfig.ExecStart = whoami pkgs;
  };
in
pkgs.testers.runNixOSTest {
  name = "examples-vpn-tunnel";

  nodes.client =
    { pkgs, ... }:
    {
      virtualisation.vlans = [ 1 ];
      environment.systemPackages = [ pkgs.curl ];
      networking.firewall.allowedTCPPorts = [ 7000 ];
      systemd.services.whoami = whoamiService pkgs;
    };

  nodes.nas =
    { lib, pkgs, ... }:
    {
      virtualisation.vlans = [ 1 ];
      # The NAS's address in the example
      networking.interfaces.eth1.ipv4.addresses = lib.mkForce [
        {
          address = "192.168.1.10";
          prefixLength = 24;
        }
      ];
      networking.firewall.allowedTCPPorts = [ 7000 ];
      systemd.services.whoami = whoamiService pkgs;
    };

  nodes.vpn =
    { pkgs, ... }:
    {
      virtualisation.vlans = [ 2 ];
      environment.systemPackages = [ pkgs.socat ];
      networking.firewall = {
        allowedUDPPorts = [ 51820 ];
        allowedTCPPorts = [ 7000 ];
      };
      networking.wireguard.interfaces.wg0 = {
        ips = [ "10.64.0.1/16" ];
        listenPort = 51820;
        privateKeyFile = toString (pkgs.writeText "vpn.key" keys.peer1.privateKey);
        peers = [
          {
            inherit (keys.peer0) publicKey;
            allowedIPs = [ "10.64.1.2/32" ];
          }
        ];
      };
      systemd.services.whoami = whoamiService pkgs;
    };

  nodes.machine =
    {
      lib,
      pkgs,
      nodes,
      ...
    }:
    {
      imports = [
        module
        ../../../../examples/vpn-tunnel/configuration.nix
      ];

      environment.systemPackages = [
        pkgs.curl
        pkgs.socat
        pkgs.conntrack-tools
      ];
      # eth1 is the LAN, eth2 leads to vpn.
      virtualisation.vlans = [
        1
        2
      ];

      networking.nat.externalInterface = lib.mkForce "eth1";
      networking.wireguard.interfaces.wg0 = {
        privateKeyFile = lib.mkForce (toString (pkgs.writeText "wg0.key" keys.peer0.privateKey));
        peers = lib.mkForce [
          {
            inherit (keys.peer1) publicKey;
            endpoint = "${nodes.vpn.networking.primaryIPAddress}:51820";
            allowedIPs = [
              "0.0.0.0/0"
              "::/0"
            ];
          }
        ];
      };
    };

  testScript =
    { nodes, ... }:
    ''
      host_ip = "${nodes.machine.networking.primaryIPAddress}"
      client_ip = "${nodes.client.networking.primaryIPAddress}"
      vpn_ip = "${nodes.vpn.networking.primaryIPAddress}"


      def connect(addr: str, port: int, ns: str = "") -> str:
          prefix = f"ip netns exec {ns} " if ns else ""
          return f"{prefix}socat -u TCP:{addr}:{port},connect-timeout=3 STDOUT"


      # Transmission answers an RPC request without its session id with 409,
      # and a client that rpc-whitelist doesn't list with 403.
      def rpc_status(addr: str) -> str:
          return "curl -s -o /dev/null -w '%{http_code}' --max-time 5 http://" + addr + ":9091/transmission/rpc"


      start_all()
      for node in [client, nas, vpn]:
          node.wait_for_unit("whoami.service")
      vpn.wait_for_unit("wireguard-wg0.service")
      machine.wait_for_unit("multi-user.target")
      machine.wait_for_unit("transmission.service")

      with subtest("(1) the namespace reaches the internet through the tunnel"):
          peer = machine.wait_until_succeeds(connect(vpn_ip, 7000, "wg")).strip()
          assert peer == "10.64.1.2", f"vpn saw {peer}, not the tunnel's address (10.64.1.2)"

      with subtest("(3) a LAN client reaches the web interface through the host, by its own address"):
          status = client.wait_until_succeeds(rpc_status(host_ip)).strip()
          assert status == "409", f"Transmission answered {status}, not 409"
          # The namespace's firewall tracked the connection from the client's
          # address, not from the host's end of the veth.
          machine.succeed(f"ip netns exec wg conntrack -L -p tcp --dport 9091 | grep -F 'src={client_ip} '")

      with subtest("(3) the host reaches the web interface at the namespace's end of the veth"):
          status = machine.succeed(rpc_status("192.168.15.1")).strip()
          assert status == "409", f"Transmission answered {status}, not 409"

      with subtest("(4) the peer port is open on the tunnel, and not on the veth"):
          vpn.wait_until_succeeds("socat -u /dev/null TCP:10.64.1.2:60729,connect-timeout=3")
          machine.fail("socat -u /dev/null TCP:192.168.15.1:60729,connect-timeout=3")

      with subtest("(6) the namespace reaches the NAS outside the tunnel, as the host"):
          peer = machine.succeed(connect("192.168.1.10", 7000, "wg")).strip()
          assert peer == host_ip, f"the NAS saw {peer}, not the host ({host_ip})"

      with subtest("(5) the kill switch stops connections to the rest of the LAN"):
          # The route and the masquerading cover the whole LAN, so only the
          # kill switch stops this connection.
          machine.fail(connect(client_ip, 7000, "wg"))

      with subtest("(5) when WireGuard stops, nothing reaches the internet"):
          machine.succeed("systemctl stop wireguard-wg0.service")
          machine.fail(connect(vpn_ip, 7000, "wg"))
    '';
}
