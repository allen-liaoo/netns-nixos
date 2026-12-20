# VM test of switching configurations with veth pairs:
#   - switching a namespace's firewall backend doesn't recreate the pairs
#     with an end in it, which only wait for its firewall;
#   - a change to a pair itself (renaming its host end) recreates it, and
#     the units on its other end come back.
{
  pkgs,
  module,
}:
let
  addr = address: {
    ipv4.addresses = [
      {
        inherit address;
        prefixLength = 30;
      }
    ];
  };
in
pkgs.testers.runNixOSTest {
  name = "netns-switch";

  nodes.machine = {
    imports = [ module ];

    networking.namespaces.a = { };
    networking.namespaces.b = { };
    networking.veths = {
      ab = {
        ve-ab = {
          namespace = "a";
          interface = addr "10.251.0.1";
        };
        ve-ba = {
          namespace = "b";
          interface = addr "10.251.0.2";
        };
      };
      host = {
        ve-a = {
          namespace = "a";
          interface = addr "10.250.0.2";
        };
        ve-a-host.interface = addr "10.250.0.1";
      };
    };

    # b loads its firewall with iptables instead of nftables.
    specialisation.backend.configuration = {
      networking.namespaces.b.config.networking.nftables.enable = false;
    };
    # The host end of the pair to a is renamed.
    specialisation.rename.configuration = {
      networking.veths.host.ve-a-host.name = "ve-a-h2";
    };
  };

  testScript =
    { nodes, ... }:
    let
      ip = "${pkgs.iproute2}/bin/ip";
      toplevel = nodes.machine.system.build.toplevel;
    in
    ''
      def switch(system: str) -> None:
          machine.succeed(f"{system}/bin/switch-to-configuration test")


      def invocation(unit: str) -> str:
          return machine.succeed(f"systemctl show -P InvocationID {unit}").strip()


      def has_address(ns: str | None, dev: str, address: str) -> None:
          netns = f"-n {ns} " if ns else ""
          machine.wait_until_succeeds(f"${ip} {netns}-4 addr show dev {dev} | grep -F {address}/30", timeout=60)


      def pairs_work(host_end: str) -> None:
          has_address("a", "ve-ab", "10.251.0.1")
          has_address("b", "ve-ba", "10.251.0.2")
          has_address("a", "ve-a", "10.250.0.2")
          has_address(None, host_end, "10.250.0.1")
          machine.wait_until_succeeds("${ip} netns exec a ping -c1 -W1 10.251.0.2", timeout=60)
          machine.wait_until_succeeds("${ip} netns exec a ping -c1 -W1 10.250.0.1", timeout=60)


      machine.start()
      machine.wait_for_unit("netns-a.target")
      machine.wait_for_unit("netns-b.target")

      with subtest("boot: both pairs work"):
          pairs_work("ve-a-host")

      with subtest("switching b's firewall backend leaves the pairs alone"):
          before = {u: invocation(u) for u in ["veth-ab.service", "veth-host.service"]}
          switch("${toplevel}/specialisation/backend")
          machine.wait_for_unit("netns-b-firewall.service")
          after = {u: invocation(u) for u in before}
          assert before == after, f"recreated: {[u for u in before if before[u] != after[u]]}"
          pairs_work("ve-a-host")

      with subtest("renaming the host end recreates its pair, and a's units on it come back"):
          switch("${toplevel}")
          machine.wait_for_unit("netns-b-nftables.service")
          before = invocation("veth-host.service")
          switch("${toplevel}/specialisation/rename")
          assert invocation("veth-host.service") != before, "veth-host wasn't recreated"
          machine.wait_for_unit("netns-a-network-addresses-ve-a.service")
          machine.fail("${ip} link show ve-a-host")
          pairs_work("ve-a-h2")
    '';
}
