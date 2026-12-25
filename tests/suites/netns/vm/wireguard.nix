# VM test of WireGuard with namespaces. One machine, with one tunnel whose
# two ends cover both ways to use WireGuard with a namespace:
#
#   [a]  wg-a 10.100.0.1, socket in a, :51821
#          │  ve-a 10.253.0.2 ── ve-a-host 10.253.0.1
#   host socket :51820, for
#   [b]  wg-b 10.100.0.2
#
#   - wg-a is declared in a's `config`: its service is harvested, and the
#     interface and its UDP socket are both in a.
#   - wg-b is declared on the host with interfaceNamespace = "b": its UDP
#     socket stays on the host and the interface is moved into b.
# The encrypted traffic therefore crosses from a namespace to the host.
# Each interface also has an address from networking.interfaces, set by an
# address unit rather than WireGuard's own unit, which must come back when
# the WireGuard unit restarts and recreates the interface.
{
  pkgs,
  module,
}:
pkgs.testers.runNixOSTest {
  name = "netns-wireguard";

  nodes.machine =
    { pkgs, ... }:
    let
      keys = import "${pkgs.path}/nixos/tests/wireguard/snakeoil-keys.nix";
    in
    {
      imports = [ module ];

      environment.systemPackages = [ pkgs.wireguard-tools ];

      networking.interfaces.ve-a-host.ipv4.addresses = [
        {
          address = "10.253.0.1";
          prefixLength = 30;
        }
      ];
      networking.firewall.allowedUDPPorts = [ 51820 ];

      networking.veths.a = {
        a.interface = "ve-a";
        _host.interface = "ve-a-host";
      };
      networking.namespaces.a = {
        config = {
          networking.interfaces.ve-a.ipv4.addresses = [
            {
              address = "10.253.0.2";
              prefixLength = 30;
            }
          ];
          networking.interfaces.wg-a.ipv4.addresses = [
            {
              address = "10.101.0.1";
              prefixLength = 24;
            }
          ];
          networking.firewall.allowedUDPPorts = [ 51821 ];
          networking.wireguard.interfaces.wg-a = {
            ips = [ "10.100.0.1/24" ];
            listenPort = 51821;
            privateKeyFile = toString (pkgs.writeText "wg-a.key" keys.peer0.privateKey);
            peers = [
              {
                inherit (keys.peer1) publicKey;
                allowedIPs = [ "10.100.0.2/32" ];
                endpoint = "10.253.0.1:51820";
              }
            ];
          };
        };
      };

      networking.namespaces.b.config.networking.interfaces.wg-b.ipv4.addresses = [
        {
          address = "10.101.0.2";
          prefixLength = 24;
        }
      ];
      networking.wireguard.interfaces.wg-b = {
        interfaceNamespace = "b";
        ips = [ "10.100.0.2/24" ];
        listenPort = 51820;
        privateKeyFile = toString (pkgs.writeText "wg-b.key" keys.peer1.privateKey);
        peers = [
          {
            inherit (keys.peer0) publicKey;
            allowedIPs = [ "10.100.0.1/32" ];
            endpoint = "10.253.0.2:51821";
          }
        ];
      };
    };

  testScript = ''
    def udp_listeners(port: int, ns: str = "") -> str:
        prefix = f"ip netns exec {ns} " if ns else ""
        return machine.succeed(f"{prefix}ss -Hlun 'sport = :{port}'").strip()


    def tunnel_works() -> None:
        machine.wait_until_succeeds("ip netns exec a ping -c1 -W1 10.100.0.2")
        machine.succeed("ip netns exec b ping -c1 -W1 10.100.0.1")
        handshake = machine.succeed("ip netns exec b wg show wg-b latest-handshakes").split()[1]
        assert handshake != "0", "wg-b has no handshake"


    def has_address(ns: str, dev: str, address: str) -> None:
        machine.wait_until_succeeds(f"ip -n {ns} -4 addr show dev {dev} | grep -F {address}/24", timeout=60)


    machine.start()
    for unit in ["netns-a.target", "netns-b.target", "netns-a-wireguard-wg-a.service", "wireguard-wg-b.service"]:
        machine.wait_for_unit(unit)

    with subtest("in a's config: wg-a and its socket are in a"):
        machine.succeed("ip -n a link show wg-a")
        machine.fail("ip link show wg-a")
        assert udp_listeners(51821, "a"), "no socket on :51821 in a"
        assert not udp_listeners(51821), "wg-a's socket is on the host"

    with subtest("with interfaceNamespace: wg-b is in b, its socket on the host"):
        machine.succeed("ip -n b link show wg-b")
        machine.fail("ip link show wg-b")
        assert udp_listeners(51820), "no socket on :51820 on the host"
        assert not udp_listeners(51820, "b"), "wg-b's socket is in b"

    with subtest("the tunnel carries traffic between a and b"):
        tunnel_works()
        has_address("a", "wg-a", "10.101.0.1")
        has_address("b", "wg-b", "10.101.0.2")

    with subtest("addresses come back when a WireGuard unit recreates its interface"):
        machine.succeed("systemctl restart netns-a-wireguard-wg-a.service")
        has_address("a", "wg-a", "10.101.0.1")
        machine.succeed("systemctl restart wireguard-wg-b.service")
        has_address("b", "wg-b", "10.101.0.2")
        tunnel_works()

    with subtest("wg-b stops and comes back with b"):
        machine.succeed("systemctl stop netns@b.service")
        state = machine.succeed("systemctl is-active wireguard-wg-b.service || true").strip()
        assert state == "inactive", f"wireguard-wg-b is {state}"
        assert not udp_listeners(51820), "wg-b's socket outlived b"
        machine.succeed("systemctl start netns-b.target")
        machine.wait_for_unit("wireguard-wg-b.service")
        tunnel_works()
  '';
}
