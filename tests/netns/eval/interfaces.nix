# Interfaces created in or moved into a namespace.
#
# nic: a moved NIC (eth1) and a veth, with the nftables firewall.
# ipt: a veth, with the iptables firewall.
# tt: a tun interface (virtual), whose upstream netdev unit names a device
# unit.
{ lib, h }:
{
  module = {
    networking.namespaces.tt.config.networking.interfaces.tun0 = {
      virtual = true;
      virtualType = "tun";
    };
    networking.namespaces.nic = {
      veths.ve-nic.peer.name = "ve-nic-host";
      interfaces = [ "eth1" ];
      config.networking.interfaces.eth1.ipv4.addresses = [
        {
          address = "192.0.2.2";
          prefixLength = 24;
        }
      ];
    };
    networking.namespaces.ipt = {
      veths.ve-ipt.peer.name = "ve-ipt-host";
      config = {
        networking.nftables.enable = false;
        networking.interfaces.ve-ipt.ipv4.addresses = [
          {
            address = "10.251.0.2";
            prefixLength = 30;
          }
        ];
      };
    };
  };

  badModule.networking.namespaces = {
    # Veth names the kernel rejects.
    names.veths = {
      ve-name-too-long.peer.name = "ve-ok-host";
      ve-exactly-15ch.peer.name = "ve:colon";
    };
    # One pair, declared from both of its namespaces.
    mira.veths.ve-mira.peer = {
      name = "ve-mirb";
      namespace = "mirb";
    };
    mirb.veths.ve-mirb.peer = {
      name = "ve-mira";
      namespace = "mira";
    };
    # Two pairs whose host ends share a name.
    dupa.veths.ve-dupa.peer.name = "ve-dup-host";
    dupb.veths.ve-dupb.peer.name = "ve-dup-host";
    # A pair whose two ends have the same name in the same namespace.
    loop.veths.ve-loop.peer = {
      name = "ve-loop";
      namespace = "loop";
    };
  };

  tests =
    { cfg, bad }:
    {
      # Between boot and the move, eth1 is on the host, where root's dhcpcd
      # would otherwise configure it. A VM test can't reliably provoke that
      # race, so this checks the guard.
      testRootDhcpcdLeavesMovedNicAlone = {
        expr = lib.elem "eth1" cfg.networking.dhcpcd.denyInterfaces;
        expected = true;
      };

      # That warning is for addresses set on the host's side, which the move
      # drops. eth1's are set in nic's config, where they belong.
      testNamespaceAddressesOnMovedNicDontWarn = {
        expr = lib.filter (lib.hasInfix "interfaces.eth1") cfg.warnings;
        expected = [ ];
      };

      # Upstream makes a tun/tap's netdev unit wantedBy the interface's
      # device unit. On the host, that's the device of a host interface with
      # the same name, whose appearance would start the namespace's unit.
      # Harvested units keep no such dependency.
      testHarvestedUnitsHaveNoNetDevices = {
        expr = lib.filter (lib.hasPrefix "sys-subsystem-net-devices-") (
          lib.concatMap (o: cfg.systemd.services.netns-tt-tun0-netdev.${o}) [
            "wantedBy"
            "wants"
            "after"
            "bindsTo"
            "requires"
          ]
        );
        expected = [ ];
      };

      # They come up after the namespace's pre-network units (i.e. the
      # firewall), whichever backend loads it, so they never exist without
      # its rules. A VM test can't reliably catch them coming up first.
      testInterfacesWaitForPreNetworkUnits = {
        expr = lib.mapAttrs (u: fw: lib.elem fw cfg.systemd.services.${u}.after) {
          netns-nic-veth-ve-nic = "netns-nic-nftables.service";
          netns-nic-move-eth1 = "netns-nic-nftables.service";
          netns-ipt-veth-ve-ipt = "netns-ipt-firewall.service";
        };
        expected = {
          netns-nic-veth-ve-nic = true;
          netns-nic-move-eth1 = true;
          netns-ipt-veth-ve-ipt = true;
        };
      };

      # A name the kernel rejects would evaluate, and fail `ip link add` at
      # boot. Exactly 15 characters is allowed.
      testInvalidVethNamesAreRejected = {
        expr = h.failedWith "networking.namespaces.names." bad;
        expected = lib.sort lib.lessThan [
          "networking.namespaces.names.veths.ve-name-too-long: \"ve-name-too-long\" isn't a valid interface name: at most 15 characters, not \".\" or \"..\", and no \"/\", \":\" or whitespace."
          "networking.namespaces.names.veths.ve-exactly-15ch.peer.name: \"ve:colon\" isn't a valid interface name: at most 15 characters, not \".\" or \"..\", and no \"/\", \":\" or whitespace."
        ];
      };

      # Each veth end's unit deletes an interface of its name before
      # creating its pair, so two declarations of one end would evaluate,
      # then tear down each other's pair whenever either unit (re)starts.
      testVethEndsDeclaredTwiceAreRejected = {
        expr = lib.sort lib.lessThan (
          lib.filter (lib.hasInfix "is declared as a veth end more than once") (h.failedAssertions bad)
        );
        expected = lib.sort lib.lessThan (map (
          s:
          "${s}. Declare each veth pair once, in one of its namespaces, and configure each end's addresses where it lives."
        ) [
          "ve-dup-host on the host is declared as a veth end more than once: networking.namespaces.dupa.veths.ve-dupa.peer.name, networking.namespaces.dupb.veths.ve-dupb.peer.name"
          "ve-loop in namespace loop is declared as a veth end more than once: networking.namespaces.loop.veths.ve-loop, networking.namespaces.loop.veths.ve-loop.peer.name"
          "ve-mira in namespace mira is declared as a veth end more than once: networking.namespaces.mira.veths.ve-mira, networking.namespaces.mirb.veths.ve-mirb.peer.name"
          "ve-mirb in namespace mirb is declared as a veth end more than once: networking.namespaces.mira.veths.ve-mira.peer.name, networking.namespaces.mirb.veths.ve-mirb"
        ]);
      };
    };
}
