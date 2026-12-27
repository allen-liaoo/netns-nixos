# VM test of a namespace's lifecycle (netns@<name>.service):
#   - boot: the namespace, its units and an attached service come up;
#   - switch: a config change reloads the namespace's firewall in place,
#     without restarting the namespace or the services attached to it;
#   - requireFirewall: an attached service stops with the firewall and
#     doesn't start without it, unless requireFirewall = false (loose);
#   - device of a moved NIC: an attached service that requires eth1's device
#     unit starts in the namespace, and stops with eth1's move unit;
#   - move unit: when it stops, eth1 returns to the host, and when it starts
#     again, eth1 is back in the namespace with its address;
#   - stop: attached and harvested services stop, the veth goes away and the
#     moved NIC returns to the host, even while a stray process keeps the
#     namespace alive;
#   - start: a namespace that already exists at /run/netns/<name> is reused.
{
  pkgs,
  module,
}:
pkgs.testers.runNixOSTest {
  name = "netns-lifecycle";

  nodes.machine = {
    imports = [ module ];

    # eth1: a NIC to move in. assignIP defaults to false, so the host gives
    # it no address.
    virtualisation.interfaces.eth1.vlan = 1;

    networking.veths.lc = {
      lc.interface = "ve-lc";
      _host.interface = "ve-lc-host";
    };
    networking.namespaces.lc = {
      interfaces = [ "eth1" ];
      config = {
        networking.interfaces.eth1.ipv4.addresses = [
          {
            address = "192.0.2.2";
            prefixLength = 24;
          }
        ];
        networking.interfaces.ve-lc.ipv4.addresses = [
          {
            address = "10.250.0.2";
            prefixLength = 30;
          }
        ];
        networking.firewall.allowedTCPPorts = [ 8080 ];
      };
    };

    networking.interfaces.ve-lc-host.ipv4.addresses = [
      {
        address = "10.250.0.1";
        prefixLength = 30;
      }
    ];

    systemd.services.probe = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      networkNamespace = "lc";
    };

    # Depends on eth1's device unit, as per-interface daemons such as a
    # wired 802.1X supplicant do. Root's device unit for eth1 goes away with
    # the move, so the dependency has to mean eth1's move unit. Not started
    # at boot: there, root's device unit is still up when the start job
    # checks it, so only a start after the move shows the difference.
    systemd.services.nic-user = {
      requires = [ "sys-subsystem-net-devices-eth1.device" ];
      after = [ "sys-subsystem-net-devices-eth1.device" ];
      serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      networkNamespace = "lc";
    };

    # loose: a namespace whose attached services don't require its firewall.
    networking.namespaces.loose.requireFirewall = false;
    systemd.services.loose-probe = {
      wantedBy = [ "multi-user.target" ];
      serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
      networkNamespace = "loose";
    };

    # Only the namespace's firewall changes.
    specialisation.changed.configuration = {
      networking.namespaces.lc.config.networking.firewall.allowedTCPPorts = [ 8081 ];
    };
  };

  testScript =
    { nodes, ... }:
    let
      ip = "${pkgs.iproute2}/bin/ip";
      sleep = "${pkgs.coreutils}/bin/sleep";
      nft = "${pkgs.nftables}/bin/nft";
      false = "${pkgs.coreutils}/bin/false";
      # A runtime drop-in that makes the namespace's firewall fail to start.
      failFirewall = "/run/systemd/system/netns-lc-nftables.service.d";
      changed = "${nodes.machine.system.build.toplevel}/specialisation/changed";
    in
    ''
      def prop(unit: str, p: str) -> str:
          return machine.succeed(f"systemctl show -P {p} {unit}").strip()


      def state(unit: str) -> str:
          return machine.succeed(f"systemctl is-active {unit} || true").strip()


      def ns_of(unit: str) -> str:
          pid = prop(unit, "MainPID")
          return machine.succeed(f"ip netns identify {pid}").strip()


      def namespace_up(ruleset_port: int) -> None:
          machine.wait_for_unit("netns-lc.target")
          machine.wait_for_unit("probe.service")
          assert ns_of("probe.service") == "lc", "probe isn't in netns lc"
          machine.succeed("ip -n lc -br link show lo | grep -w UP")
          # eth1 is in the namespace with its address, not on the host.
          machine.fail("ip link show eth1")
          machine.wait_until_succeeds("ip -n lc -4 addr show dev eth1 | grep -F 192.0.2.2/24")
          # The host's end of the veth gets its address back from root's
          # udev-triggered address service, and the veth works.
          machine.wait_until_succeeds("ip -4 addr show dev ve-lc-host | grep -F 10.250.0.1/30")
          machine.wait_until_succeeds("ping -c1 -W1 10.250.0.2")
          machine.succeed(f"ip netns exec lc ${nft} list ruleset | grep -w {ruleset_port}")


      lifecycle = [
          "netns@lc.service",
          "probe.service",
          "netns-lc-nftables.service",
          "netns-lc-move-eth1.service",
          "veth-lc.service",
          "netns-lc-network-addresses-eth1.service",
      ]

      machine.start()

      with subtest("boot: the namespace and an attached service come up"):
          namespace_up(8080)
          machine.fail("ip netns exec lc ${nft} list ruleset | grep -w 8081")

      with subtest("device of a moved NIC: an attached service on eth1's device starts in the namespace"):
          # eth1 is already moved. Without the translation, the start job
          # waits for root's device unit, which never comes back, and fails
          # at the device timeout.
          machine.succeed("systemctl start nic-user.service")
          assert ns_of("nic-user.service") == "lc", "nic-user isn't in netns lc"

      with subtest("switch: the firewall reloads without restarting the namespace"):
          before = {u: prop(u, "InvocationID") for u in lifecycle}
          machine.succeed("${changed}/bin/switch-to-configuration test")
          namespace_up(8081)
          after = {u: prop(u, "InvocationID") for u in lifecycle}
          restarted = [u for u in lifecycle if before[u] != after[u]]
          assert not restarted, f"restarted by the switch: {restarted}"

      with subtest("requireFirewall: the attached service stops with the firewall and doesn't start without it"):
          machine.succeed("systemctl stop netns-lc-nftables.service")
          assert state("probe.service") != "active", "probe kept running without the firewall"
          assert state("netns@lc.service") == "active", "the namespace stopped too"
          machine.succeed(
              "mkdir -p ${failFirewall}",
              "printf '[Service]\\nExecStartPre=${false}\\n' > ${failFirewall}/fail.conf",
              "systemctl daemon-reload",
          )
          machine.fail("systemctl start probe.service")
          assert state("probe.service") != "active", "probe started although its firewall failed"
          machine.succeed("rm -r ${failFirewall}", "systemctl daemon-reload", "systemctl start probe.service")
          assert state("netns-lc-nftables.service") == "active", "starting probe didn't start the firewall"
          namespace_up(8081)

      with subtest("requireFirewall = false: the attached service keeps running without the firewall"):
          machine.wait_for_unit("loose-probe.service")
          machine.succeed("systemctl stop netns-loose-nftables.service")
          assert state("loose-probe.service") == "active", "loose-probe stopped with the firewall"
          machine.succeed("systemctl start netns-loose-nftables.service")

      with subtest("move unit: eth1 returns, then comes back with its address"):
          # The requireFirewall subtests stopped nic-user with the firewall.
          machine.succeed("systemctl start nic-user.service")
          machine.succeed("systemctl stop netns-lc-move-eth1.service")
          assert state("netns-lc-network-addresses-eth1.service") == "inactive", "eth1's address unit kept running"
          assert state("nic-user.service") == "inactive", "nic-user kept running without eth1"
          machine.succeed("ip link show eth1")
          machine.succeed("systemctl start netns-lc-move-eth1.service")
          namespace_up(8081)

      with subtest("stop: services stop and eth1 returns, despite a stray process"):
          machine.succeed("systemd-run --unit=stray ${ip} netns exec lc ${sleep} infinity")
          machine.wait_for_unit("stray.service")
          machine.succeed("systemctl stop netns@lc.service")
          not_stopped = {u: s for u in lifecycle + ["netns-lc.target", "netns-lc-online.target"] if (s := state(u)) != "inactive"}
          assert not not_stopped, f"not stopped cleanly: {not_stopped}"
          machine.fail("test -e /run/netns/lc")
          machine.succeed("ip link show eth1")
          machine.fail("ip link show ve-lc-host")
          # The stray process still holds the old namespace.
          assert state("stray.service") == "active", "stray process died"
          stray = prop("stray.service", "MainPID")
          machine.fail(f"test $(readlink /proc/{stray}/ns/net) = $(readlink /proc/1/ns/net)")
          machine.succeed("systemctl stop stray.service")

      with subtest("start: an existing /run/netns/lc is reused"):
          machine.succeed("ip netns add lc", "ip -n lc link add marker0 type dummy")
          machine.succeed("systemctl start netns-lc.target probe.service")
          namespace_up(8081)
          machine.succeed("ip -n lc link show marker0")
    '';
}
