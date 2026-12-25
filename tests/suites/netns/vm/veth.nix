# VM test of veth pairs (networking.veths) across a restart of one of their
# namespaces, which deletes the pair and creates it again:
#   - between namespaces a and b: when b comes back, a's end gets its
#     address back, though nothing in a restarted;
#   - between the host and a: when a comes back, the host's end gets its
#     address back (root's udev sees it reappear);
#   - while a is stopped, starting b doesn't bring up a's units on their
#     shared pair, since a's firewall isn't loaded;
#   - a bridge (br0) in hub over veths to x and y, with a VLAN (vl9) over
#     it: when x comes back, br0 has both members again, vl9 exists again,
#     and the interfaces' sysctls are back. br0 is up only while both
#     members exist, and starting x doesn't start y.
# Every pair carries traffic, before and after.
{
  pkgs,
  module,
}:
let
  addr = address: prefixLength: {
    ipv4.addresses = [ { inherit address prefixLength; } ];
  };
in
pkgs.testers.runNixOSTest {
  name = "netns-veth";

  nodes.machine = {
    imports = [ module ];

    networking.namespaces.a = { };
    networking.namespaces.b = { };
    networking.namespaces.x = { };
    networking.namespaces.y = { };
    networking.namespaces.hub.config.networking = {
      bridges.br0.interfaces = [
        "ve-hx"
        "ve-hy"
      ];
      interfaces.br0 = addr "10.253.0.1" 24 // {
        proxyARP = true;
      };
      interfaces.ve-hx.proxyARP = true;
      vlans.vl9 = {
        id = 9;
        interface = "br0";
      };
      interfaces.vl9 = addr "10.254.0.1" 30 // {
        proxyARP = true;
      };
    };
    networking.veths = {
      ab = {
        a = {
          interface = "ve-ab";
          config = addr "10.251.0.1" 30;
        };
        b = {
          interface = "ve-ba";
          config = addr "10.251.0.2" 30;
        };
      };
      host = {
        a = {
          interface = "ve-a";
          config = addr "10.250.0.2" 30;
        };
        _host = {
          interface = "ve-a-host";
          config = addr "10.250.0.1" 30;
        };
      };
      hx = {
        hub.interface = "ve-hx";
        x = {
          interface = "ve-xh";
          config = addr "10.253.0.2" 24;
        };
      };
      hy = {
        hub.interface = "ve-hy";
        y = {
          interface = "ve-yh";
          config = addr "10.253.0.3" 24;
        };
      };
    };
  };

  testScript =
    let
      ip = "${pkgs.iproute2}/bin/ip";
    in
    ''
      def has_address(ns: str | None, dev: str, address: str) -> None:
          netns = f"-n {ns} " if ns else ""
          machine.wait_until_succeeds(f"${ip} {netns}-4 addr show dev {dev} | grep -F {address}/", timeout=60)


      def state(unit: str) -> str:
          return machine.succeed(f"systemctl is-active {unit} || true").strip()


      def restart(ns: str) -> None:
          machine.succeed(f"systemctl stop netns@{ns}.service")
          machine.succeed(f"systemctl start netns-{ns}.target")
          machine.wait_for_unit(f"netns-{ns}.target")


      # Traffic in both directions: each end reaches the other.
      def pair_between_namespaces_works() -> None:
          has_address("a", "ve-ab", "10.251.0.1")
          has_address("b", "ve-ba", "10.251.0.2")
          machine.wait_until_succeeds("${ip} netns exec a ping -c1 -W1 10.251.0.2", timeout=60)
          machine.wait_until_succeeds("${ip} netns exec b ping -c1 -W1 10.251.0.1", timeout=60)


      def pair_to_host_works() -> None:
          has_address("a", "ve-a", "10.250.0.2")
          has_address(None, "ve-a-host", "10.250.0.1")
          machine.wait_until_succeeds("ping -c1 -W1 10.250.0.2", timeout=60)
          machine.wait_until_succeeds("${ip} netns exec a ping -c1 -W1 10.250.0.1", timeout=60)


      # br0 has both members, its address and vl9 over it, the sysctls
      # are set, and hub reaches x and y through it.
      def bridge_works() -> None:
          for member in ["ve-hx", "ve-hy"]:
              machine.wait_until_succeeds(f"${ip} -n hub link show dev {member} | grep -F 'master br0'", timeout=60)
          has_address("hub", "br0", "10.253.0.1")
          has_address("hub", "vl9", "10.254.0.1")
          for dev in ["br0", "ve-hx", "vl9"]:
              machine.wait_until_succeeds(f"${ip} netns exec hub cat /proc/sys/net/ipv4/conf/{dev}/proxy_arp | grep -x 1", timeout=60)
          machine.wait_until_succeeds("${ip} netns exec hub ping -c1 -W1 10.253.0.2", timeout=60)
          machine.wait_until_succeeds("${ip} netns exec hub ping -c1 -W1 10.253.0.3", timeout=60)


      machine.start()
      for ns in ["a", "b", "x", "y", "hub"]:
          machine.wait_for_unit(f"netns-{ns}.target")

      with subtest("boot: every pair carries traffic"):
          pair_between_namespaces_works()
          pair_to_host_works()
          bridge_works()

      with subtest("a pair between namespaces: a's end gets its address back when b restarts"):
          restart("b")
          pair_between_namespaces_works()

      with subtest("a pair to the host: the host's end gets its address back when a restarts"):
          restart("a")
          pair_to_host_works()
          pair_between_namespaces_works()

      with subtest("while a is stopped, starting b doesn't bring up a's units on their pair"):
          machine.succeed("systemctl stop netns@a.service netns@b.service")
          machine.succeed("systemctl start netns-b.target")
          machine.wait_for_unit("netns-b.target")
          # The pair exists, but a's firewall isn't loaded, so a's end
          # stays unconfigured.
          machine.succeed("${ip} -n a link show dev ve-ab")
          assert state("netns-a-nftables.service") != "active", "a's firewall started"
          assert state("netns-a-network-addresses-ve-ab.service") != "active", "a's address unit started"
          machine.fail("${ip} -n a -4 addr show dev ve-ab | grep -F 10.251.0.1/")
          machine.succeed("systemctl start netns-a.target")
          machine.wait_for_unit("netns-a.target")
          pair_between_namespaces_works()
          pair_to_host_works()

      with subtest("a bridge member's namespace restarts: br0, its members, vl9 and their sysctls come back"):
          restart("x")
          bridge_works()

      with subtest("a bridge is up only while all of its members exist"):
          machine.succeed("systemctl stop netns@x.service netns@y.service")
          machine.fail("${ip} -n hub link show dev br0")
          machine.succeed("systemctl start netns-x.target")
          machine.wait_for_unit("netns-x.target")
          # hy's unit can't start without y, so br0 stays down, and
          # starting x didn't start y.
          machine.fail("${ip} -n hub link show dev br0")
          assert state("netns@y.service") != "active", "starting x started y"
          machine.succeed("systemctl start netns-y.target")
          machine.wait_for_unit("netns-y.target")
          bridge_works()
    '';
}
