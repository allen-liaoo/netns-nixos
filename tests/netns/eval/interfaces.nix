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

  # Veth names the kernel rejects.
  badModule.networking.namespaces.names.veths = {
    ve-name-too-long.peer.name = "ve-ok-host";
    ve-exactly-15ch.peer.name = "ve:colon";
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
    };
}
