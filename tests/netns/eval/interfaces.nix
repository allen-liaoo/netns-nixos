# Interfaces created in or moved into a namespace.
#
# nic: a moved NIC (eth1) with a VLAN over it (vl7), and a veth to the host,
# whose host end has an address (`interface`), with the nftables firewall.
# ipt: a veth to the host, whose namespace end has an address, with the
# iptables firewall.
# cross: a veth between nic and ipt, whose ends share a name (`name`).
# same: a veth with both ends in nic.
# off: a disabled namespace, with a veth to the host.
# tt: a tun interface (virtual), whose upstream netdev unit names a device
# unit.
{ lib, h }:
let
  addr = address: prefixLength: { ipv4.addresses = [ { inherit address prefixLength; } ]; };
  invalidIfname = "isn't a valid interface name: at most 15 characters, not \".\" or \"..\", and no \"/\", \":\" or whitespace.";
in
{
  module = {
    networking.namespaces.tt.config.networking.interfaces.tun0 = {
      virtual = true;
      virtualType = "tun";
    };
    networking.namespaces.nic = {
      interfaces = [ "eth1" ];
      config.networking = {
        interfaces.eth1 = addr "192.0.2.2" 24;
        vlans.vl7 = {
          id = 7;
          interface = "eth1";
        };
      };
    };
    networking.namespaces.ipt.config.networking.nftables.enable = false;
    networking.namespaces.off.enable = false;
    networking.veths = {
      nic = {
        ve-nic.namespace = "nic";
        ve-nic-host.interface = addr "10.252.0.1" 30;
      };
      ipt = {
        ve-ipt = {
          namespace = "ipt";
          interface = addr "10.251.0.2" 30;
        };
        ve-ipt-host = { };
      };
      cross = {
        in-nic = {
          namespace = "nic";
          name = "ve-cross";
        };
        in-ipt = {
          namespace = "ipt";
          name = "ve-cross";
        };
      };
      same = {
        ve-s1.namespace = "nic";
        ve-s2 = {
          namespace = "nic";
          interface = addr "10.248.0.2" 30;
        };
      };
      off = {
        ve-off.namespace = "off";
        ve-off-host.interface = addr "10.249.0.1" 30;
      };
    };
  };

  badModule = {
    networking.namespaces.vbad.interfaces = [ "eth7" ];
    networking.veths =
      let
        # A pair with end `name` in vbad, and the ends in `others`.
        inBad = name: others: { ${name}.namespace = "vbad"; } // others;
      in
      {
        # Names the kernel rejects. Exactly 15 characters is allowed.
        names = inBad "ve-name-too-long" { "ve:colon" = { }; };
        ok15 = inBad "ve-exactly-15ch" { ve-ok15-host = { }; };
        # A name that can't be part of a unit name.
        "bad pair" = inBad "ve-bp" { ve-bp-host = { }; };
        # Not two ends.
        one = inBad "ve-one" { };
        three = inBad "ve-t1" {
          ve-t2 = { };
          ve-t3 = { };
        };
        # No end in a namespace.
        hosts = {
          ve-h1 = { };
          ve-h2 = { };
        };
        # An end in a namespace that isn't declared.
        ghost = {
          ve-gh.namespace = "nope";
          ve-gh-host = { };
        };
        # Two pairs whose host ends share a name.
        dupa = inBad "ve-dupa" { ve-dup-host = { }; };
        dupb = inBad "ve-dupb" { ve-dup-host = { }; };
        # A pair whose two ends have the same name in the same namespace.
        loop = {
          x = {
            namespace = "vbad";
            name = "ve-loop";
          };
          y = {
            namespace = "vbad";
            name = "ve-loop";
          };
        };
        # An end named like a NIC moved into its namespace.
        moved = inBad "eth7" { ve-mv-host = { }; };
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

      # Upstream ties each unit to the device unit of every interface it's
      # built on, and makes netdev units (tun0's here) wantedBy their own
      # device unit. On the host, that's the device of a host interface with
      # the same name, whose appearance would start the namespace's unit.
      # tun/tap units also wait for dev-net-tun.device, which only exists
      # where the host's udev tags it. No harvested unit keeps either.
      testHarvestedUnitsHaveNoHostDevices = {
        expr = lib.filter (u: lib.hasPrefix "sys-subsystem-net-devices-" u || u == "dev-net-tun.device") (
          lib.concatMap
            (
              ns:
              lib.concatMap (
                u:
                lib.concatMap (o: cfg.systemd.services."netns-${ns}-${u}".${o}) [
                  "wantedBy"
                  "wants"
                  "after"
                  "bindsTo"
                  "requires"
                  "partOf"
                  "requisite"
                ]
              ) (lib.attrNames cfg.networking.namespaces.${ns}.harvested)
            )
            [
              "tt"
              "nic"
              "ipt"
            ]
        );
        expected = [ ];
      };

      # The nested evaluation isn't a container, so upstream ties units to the
      # devices of the interfaces they're built on: eth1's address unit is
      # bound to and wanted by eth1's device, vl7 (a VLAN over eth1) is bound
      # to it, and tun0's netdev unit to /dev/net/tun. On the host, a device
      # in wantedBy becomes the namespace's network target, as upstream does
      # in a container, so the address unit still starts; a device in any
      # other list is dropped. (eth1's address unit is also bound to its move
      # unit, and every unit to its anchor.)
      testDeviceDependenciesAreTranslated =
        let
          nested = ns: u: cfg.networking.namespaces.${ns}.eval.config.systemd.services.${u};
          host = ns: u: cfg.systemd.services."netns-${ns}-${u}";
          eth1 = "sys-subsystem-net-devices-eth1.device";
        in
        {
          expr = {
            nested = {
              addressWantedBy = lib.elem eth1 (nested "nic" "network-addresses-eth1").wantedBy;
              addressBindsTo = lib.elem eth1 (nested "nic" "network-addresses-eth1").bindsTo;
              vlanBindsTo = lib.elem eth1 (nested "nic" "vl7-netdev").bindsTo;
              tunBindsTo = lib.elem "dev-net-tun.device" (nested "tt" "tun0-netdev").bindsTo;
            };
            host = {
              addressWantedBy = (host "nic" "network-addresses-eth1").wantedBy;
              addressBindsTo = (host "nic" "network-addresses-eth1").bindsTo;
              vlanBindsTo = (host "nic" "vl7-netdev").bindsTo;
              vlanWantedBy = (host "nic" "vl7-netdev").wantedBy;
              tunBindsTo = (host "tt" "tun0-netdev").bindsTo;
            };
          };
          expected = {
            nested = {
              addressWantedBy = true;
              addressBindsTo = true;
              vlanBindsTo = true;
              tunBindsTo = true;
            };
            host = {
              addressWantedBy = [ "netns-nic-network.target" ];
              addressBindsTo = [
                "netns@nic.service"
                "netns-nic-move-eth1.service"
              ];
              vlanBindsTo = [ "netns@nic.service" ];
              vlanWantedBy = [ "netns-nic-network.target" ];
              tunBindsTo = [ "netns@tt.service" ];
            };
          };
        };

      # They come up after the namespace's pre-network units (i.e. the
      # firewall), whichever backend loads it, so they never exist without
      # its rules. A pair between namespaces waits for both firewalls. A VM
      # test can't reliably catch them coming up first.
      testInterfacesWaitForPreNetworkUnits = {
        expr = lib.mapAttrs (u: lib.all (fw: lib.elem fw cfg.systemd.services.${u}.after)) {
          veth-nic = [ "netns-nic-nftables.service" ];
          netns-nic-move-eth1 = [ "netns-nic-nftables.service" ];
          veth-ipt = [ "netns-ipt-firewall.service" ];
          veth-cross = [
            "netns-nic-nftables.service"
            "netns-ipt-firewall.service"
          ];
        };
        expected = {
          veth-nic = true;
          netns-nic-move-eth1 = true;
          veth-ipt = true;
          veth-cross = true;
        };
      };

      # A pair between namespaces is part of both: each one's start creates
      # it, and either one's stop deletes it.
      testPairBetweenNamespacesBelongsToBoth = {
        expr = {
          inherit (cfg.systemd.services.veth-cross) description bindsTo wantedBy;
        };
        expected = {
          description = "veth ve-cross (netns ipt) <-> ve-cross (netns nic)";
          bindsTo = [
            "netns@ipt.service"
            "netns@nic.service"
          ];
          wantedBy = [
            "netns-ipt-pre.target"
            "netns-nic-pre.target"
          ];
        };
      };

      # A pair with both ends in one namespace: both are created there,
      # count as in it (no warning), and the namespace is named once.
      testPairWithinOneNamespace = {
        expr = {
          inherit (cfg.systemd.services.veth-same) bindsTo wantedBy;
          creates = lib.hasInfix "link add name ve-s1 netns nic type veth peer name ve-s2 netns nic" cfg.systemd.services.veth-same.script;
          warnings = lib.filter (lib.hasInfix "ve-s") cfg.warnings;
        };
        expected = {
          bindsTo = [ "netns@nic.service" ];
          wantedBy = [ "netns-nic-pre.target" ];
          creates = true;
          warnings = [ ];
        };
      };

      # An end's `interface` lands in the networking.interfaces of where the
      # end is, and an end without one adds nothing there.
      testInterfaceGoesWhereTheEndIs = {
        expr = {
          host = map (a: a.address) cfg.networking.interfaces.ve-nic-host.ipv4.addresses;
          ns = map (a: a.address) cfg.networking.namespaces.ipt.eval.config.networking.interfaces.ve-ipt.ipv4.addresses;
          hostUnset = cfg.networking.interfaces ? ve-ipt-host;
          nsUnset = cfg.networking.namespaces.nic.eval.config.networking.interfaces ? ve-nic;
        };
        expected = {
          host = [ "10.252.0.1" ];
          ns = [ "10.251.0.2" ];
          hostUnset = false;
          nsUnset = false;
        };
      };

      # Like the rest of a disabled namespace, its veths aren't created, and
      # their ends' `interface` isn't applied, not even on the host.
      testPairsOfDisabledNamespacesAreLeftOut = {
        expr = {
          unit = cfg.systemd.services ? veth-off;
          hostInterface = cfg.networking.interfaces ? ve-off-host;
        };
        expected = {
          unit = false;
          hostInterface = false;
        };
      };

      testInvalidVethsAreRejected = {
        expr = h.failedWith "networking.veths." bad;
        expected = lib.sort lib.lessThan [
          "networking.veths.names.ve-name-too-long.name: \"ve-name-too-long\" ${invalidIfname}"
          "networking.veths.names.ve:colon.name: \"ve:colon\" ${invalidIfname}"
          "networking.veths.one: a veth has exactly two ends, but this one has 1: ve-one."
          "networking.veths.three: a veth has exactly two ends, but this one has 3: ve-t1, ve-t2, ve-t3."
          "networking.veths.bad pair: \"bad pair\" isn't a valid pair name: letters, digits, \"_\" and \"-\", starting with a letter or digit, at most 64 characters."
          "networking.veths.hosts: both ends are on the host. Set `namespace` on one of them."
          "networking.veths.ghost.ve-gh.namespace: \"nope\" isn't declared in networking.namespaces."
        ];
      };

      # A pair's unit deletes an interface of each end's name before creating
      # the pair, so two pairs with one end would evaluate, then tear down
      # each other's pair whenever either unit (re)starts.
      testVethEndsClaimedTwiceAreRejected = {
        expr = lib.sort lib.lessThan (
          lib.filter (lib.hasInfix "is an end of more than one veth") (h.failedAssertions bad)
        );
        expected = [
          "ve-dup-host on the host is an end of more than one veth: networking.veths.dupa.ve-dup-host, networking.veths.dupb.ve-dup-host."
          "ve-loop in namespace vbad is an end of more than one veth: networking.veths.loop.x, networking.veths.loop.y."
        ];
      };

      # The pair's unit would delete the NIC in the namespace; on the host,
      # the move would take the veth end instead.
      testMovedNicNamedLikeAVethEndIsRejected = {
        expr = h.failedWith "networking.namespaces.vbad.interfaces" bad;
        expected = [
          "networking.namespaces.vbad.interfaces: eth7 is moved in, but it's also the name of a veth end in namespace vbad: networking.veths.moved.eth7.name."
        ];
      };
    };
}
