# VM test of switching configurations with veth pairs:
#   - switching a namespace's firewall backend doesn't recreate the pairs
#     with an end in it, which only wait for its firewall;
#   - a change to a pair itself (renaming its host end) recreates it, and
#     the units on its other end come back;
#   - a unit on a pair's end that is started while the pair is down is
#     skipped, not failed, whether the namespace's network target starts it
#     or switch-to-configuration restarts it in the switch that recreates
#     the pair.
{
  pkgs,
  module,
}:
let
  inherit (pkgs) lib;
  addr = address: {
    ipv4.addresses = [
      {
        inherit address;
        prefixLength = 30;
      }
    ];
  };
  hostEndRenamed = {
    networking.veths.host._host.interface = lib.mkForce "ve-a-h2";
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
        a = {
          interface = "ve-ab";
          config = addr "10.251.0.1";
        };
        b = {
          interface = "ve-ba";
          config = addr "10.251.0.2";
        };
      };
      host = {
        a = {
          interface = "ve-a";
          config = addr "10.250.0.2";
        };
        _host = {
          interface = "ve-a-host";
          config = addr "10.250.0.1";
        };
      };
    };

    # b loads its firewall with iptables instead of nftables.
    specialisation.backend.configuration = {
      networking.namespaces.b.config.networking.nftables.enable = false;
    };
    # The host end of the pair to a is renamed.
    specialisation.rename.configuration = hostEndRenamed;
    # The host end is renamed, and the address of the end in a changes, so
    # switch-to-configuration also restarts that end's address unit.
    specialisation.readdress.configuration = {
      imports = [ hostEndRenamed ];
      networking.veths.host.a.config.ipv4.addresses = lib.mkForce [
        {
          address = "10.250.0.2";
          prefixLength = 29;
        }
      ];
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


      def has_address(ns: str | None, dev: str, address: str, prefix: int = 30) -> None:
          netns = f"-n {ns} " if ns else ""
          machine.wait_until_succeeds(f"${ip} {netns}-4 addr show dev {dev} | grep -F {address}/{prefix}", timeout=60)


      def journal_cursor() -> str:
          return machine.succeed("journalctl --show-cursor -n0 -q | sed 's/^-- cursor: //'").strip()


      def no_dependency_failures(cursor: str) -> None:
          """Fails if a job failed on a dependency since the journal was at `cursor`."""
          machine.fail(f"journalctl --after-cursor='{cursor}' -o cat | grep -F \"failed with result 'dependency'\"")


      def pairs_work(host_end: str, ve_a_prefix: int = 30) -> None:
          has_address("a", "ve-ab", "10.251.0.1")
          has_address("b", "ve-ba", "10.251.0.2")
          has_address("a", "ve-a", "10.250.0.2", ve_a_prefix)
          has_address(None, host_end, "10.250.0.1")
          machine.wait_until_succeeds("${ip} netns exec a ping -c1 -W1 10.251.0.2", timeout=60)
          machine.wait_until_succeeds("${ip} netns exec a ping -c1 -W1 10.250.0.1", timeout=60)


      machine.start()
      machine.wait_for_unit("netns-a.target")
      machine.wait_for_unit("netns-b.target")

      with subtest("boot: both pairs work"):
          pairs_work("ve-a-host")

      # The network target wants veth-host's units on ve-a, but starting it
      # doesn't start veth-host: the pre target, which wants veth-host, is
      # already active.
      with subtest("starting the network target while a pair is down skips the units on it"):
          machine.succeed("systemctl stop veth-host.service")
          cursor = journal_cursor()
          machine.succeed("systemctl start netns-a-network.target")
          no_dependency_failures(cursor)
          for unit in ["netns-a-network-addresses-ve-a.service", "netns-a-sysctl-ve-a.service"]:
              machine.fail(f"systemctl is-active {unit}")
              machine.fail(f"systemctl is-failed {unit}")
          machine.succeed("systemctl start veth-host.service")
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
          cursor = journal_cursor()
          switch("${toplevel}/specialisation/rename")
          assert invocation("veth-host.service") != before, "veth-host wasn't recreated"
          machine.wait_for_unit("netns-a-network-addresses-ve-a.service")
          machine.fail("${ip} link show ve-a-host")
          pairs_work("ve-a-h2")
          no_dependency_failures(cursor)

      # switch-to-configuration restarts the changed address unit after it
      # stops veth-host and before it starts it again.
      with subtest("changing a pair and the address on its end in one switch"):
          switch("${toplevel}")
          pairs_work("ve-a-host")
          cursor = journal_cursor()
          switch("${toplevel}/specialisation/readdress")
          pairs_work("ve-a-h2", ve_a_prefix=29)
          no_dependency_failures(cursor)
    '';
}
