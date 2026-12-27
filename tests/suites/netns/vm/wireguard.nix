# VM test of WireGuard with namespaces. One machine, with tunnels whose ends
# cover the three ways to use WireGuard with a namespace:
#
#   [a]  wg-a 10.100.0.1, socket in a, :51821
#   [c]  wg-c 10.100.0.3, socket in a, :51822
#          │  ve-a 10.253.0.2 ── ve-a-host 10.253.0.1
#   host socket :51820, for
#   [b]  wg-b 10.100.0.2, a peer of both
#
#   - wg-a is declared in a's `config`: its service is harvested, and the
#     interface and its UDP socket are both in a.
#   - wg-b is declared on the host with interfaceNamespace = "b": its UDP
#     socket stays on the host and the interface is moved into b.
#   - wg-c is declared in c's `config` with socketNamespace = "a" and
#     interfaceNamespace = "init": it's created in a, so its UDP socket stays
#     there, and moved into c, which "init" means in c's config.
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
      # A third key pair, for wg-c. Test-only, like upstream's snakeoil keys.
      keyC = {
        privateKey = "YLIfwVpMlnXdDQexYOIv7YynCKJI4J40LUNZBHGSKFQ=";
        publicKey = "ZEkzd0A4Yb1TiGtYdZ3/3J+TRk5X0HbpSkYPSgoEVjg=";
      };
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
          # wg-a's socket, and wg-c's, which c puts in a.
          networking.firewall.allowedUDPPorts = [
            51821
            51822
          ];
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

      networking.namespaces.c.config.networking.wireguard.interfaces.wg-c = {
        socketNamespace = "a";
        interfaceNamespace = "init";
        ips = [ "10.100.0.3/24" ];
        listenPort = 51822;
        privateKeyFile = toString (pkgs.writeText "wg-c.key" keyC.privateKey);
        peers = [
          {
            inherit (keys.peer1) publicKey;
            allowedIPs = [ "10.100.0.2/32" ];
            endpoint = "10.253.0.1:51820";
          }
        ];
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
          {
            inherit (keyC) publicKey;
            allowedIPs = [ "10.100.0.3/32" ];
            endpoint = "10.253.0.2:51822";
          }
        ];
      };
    };

  testScript = ''
    def udp_listeners(port: int, ns: str = "") -> str:
        prefix = f"ip netns exec {ns} " if ns else ""
        return machine.succeed(f"{prefix}ss -Hlun 'sport = :{port}'").strip()


    # wg-b's latest handshake with its peer allowed `allowed_ip`: seconds since
    # the epoch, or "0" for none.
    def wg_b_handshake_with(allowed_ip: str) -> str:
        dump = machine.succeed("ip netns exec b wg show wg-b dump").splitlines()
        # After the interface's line, one tab-separated line per peer: public
        # key, preshared key, endpoint, allowed IPs, latest handshake, ...
        peers = [line.split("\t") for line in dump[1:]]
        return next(peer[4] for peer in peers if peer[3] == allowed_ip)


    def tunnel_works() -> None:
        machine.wait_until_succeeds("ip netns exec a ping -c1 -W1 10.100.0.2")
        machine.succeed("ip netns exec b ping -c1 -W1 10.100.0.1")
        assert wg_b_handshake_with("10.100.0.1/32") != "0", "wg-b has no handshake with wg-a"


    def has_address(ns: str, dev: str, address: str) -> None:
        machine.wait_until_succeeds(f"ip -n {ns} -4 addr show dev {dev} | grep -F {address}/24", timeout=60)


    machine.start()
    def c_tunnel_works() -> None:
        machine.wait_until_succeeds("ip netns exec c ping -c1 -W1 10.100.0.2")
        handshake = machine.succeed("ip netns exec c wg show wg-c latest-handshakes").split()[1]
        assert handshake != "0", "wg-c has no handshake"


    for unit in [
        "netns-a.target",
        "netns-b.target",
        "netns-c.target",
        "netns-a-wireguard-wg-a.service",
        "wireguard-wg-b.service",
        "netns-c-wireguard-wg-c.service",
    ]:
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

    with subtest("with socketNamespace = a in c's config: wg-c is in c, its socket in a"):
        machine.succeed("ip -n c link show wg-c")
        machine.fail("ip -n a link show wg-c")
        machine.fail("ip link show wg-c")
        assert udp_listeners(51822, "a"), "no socket on :51822 in a"
        assert not udp_listeners(51822, "c"), "wg-c's socket is in c"
        assert not udp_listeners(51822), "wg-c's socket is on the host"

    with subtest("the tunnel carries traffic between c and b, through a"):
        c_tunnel_works()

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

    with subtest("wg-c stops and comes back with a, its socket's namespace"):
        machine.succeed("systemctl stop netns@a.service")
        state = machine.succeed("systemctl is-active netns-c-wireguard-wg-c.service || true").strip()
        assert state == "inactive", f"netns-c-wireguard-wg-c is {state}"
        machine.fail("ip -n c link show wg-c")
        machine.succeed("systemctl start netns-a.target")
        machine.wait_for_unit("netns-c-wireguard-wg-c.service")
        c_tunnel_works()
        tunnel_works()
  '';
}
