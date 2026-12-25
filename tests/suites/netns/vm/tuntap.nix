# VM test of tun and tap interfaces in a namespace (networking.interfaces.<if>.virtual):
#   - upstream's <if>-netdev service creates them in the namespace, not on
#     the host, with their type, owner and addresses;
#   - a host interface with the same name doesn't start the namespace's
#     netdev service, and through it the namespace.
{
  pkgs,
  module,
}:
pkgs.testers.runNixOSTest {
  name = "netns-tuntap";

  nodes.machine = {
    imports = [ module ];

    # virtualOwner must name a user on the host: users aren't harvested.
    users.users.alice.isNormalUser = true;

    networking.namespaces.tt.config.networking.interfaces = {
      tun0 = {
        virtual = true;
        virtualType = "tun";
        virtualOwner = "alice";
        ipv4.addresses = [
          {
            address = "10.254.0.1";
            prefixLength = 24;
          }
        ];
      };
      tap0 = {
        virtual = true;
        virtualType = "tap";
      };
    };
  };

  testScript = ''
    def state(unit: str) -> str:
        return machine.succeed(f"systemctl is-active {unit} || true").strip()


    machine.start()
    machine.wait_for_unit("netns-tt.target")

    with subtest("tun0 and tap0 are created in the namespace, with type, owner and address"):
        tun = machine.succeed("ip -n tt -d link show dev tun0")
        assert "tun type tun" in tun and "user alice" in tun, f"tun0 isn't a tun owned by alice: {tun}"
        tap = machine.succeed("ip -n tt -d link show dev tap0")
        assert "tun type tap" in tap, f"tap0 isn't a tap: {tap}"
        machine.wait_until_succeeds("ip -n tt -4 addr show dev tun0 | grep -F 10.254.0.1/24")
        machine.fail("ip link show dev tun0")
        machine.fail("ip link show dev tap0")

    with subtest("a host interface named tun0 doesn't bring the stopped namespace back"):
        machine.succeed("systemctl stop netns@tt.service")
        machine.succeed("ip tuntap add dev tun0 mode tun")
        machine.wait_until_succeeds("systemctl is-active sys-subsystem-net-devices-tun0.device")
        machine.sleep(3)
        assert state("netns@tt.service") != "active", "the host's tun0 started netns tt again"
        assert state("netns-tt-tun0-netdev.service") != "active", "the host's tun0 started tt's tun0-netdev"
        machine.succeed("ip tuntap del dev tun0 mode tun")
  '';
}
