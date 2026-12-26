# Interfaces created in or moved into a namespace. Each group below is one
# kind of interface; the last group checks rules that every kind follows,
# across the groups above.
{ lib, h }:
let
  addr = address: prefixLength: { ipv4.addresses = [ { inherit address prefixLength; } ]; };
  unitsOf = hostConfig: nsName: import ../../../../modules/netns/lib/unit { inherit lib; } { inherit hostConfig nsName; };
  invalidIfname = "isn't a valid interface name: at most 15 characters, not \".\" or \"..\", and no \"/\", \":\" or whitespace.";
in
[
  # nic: a moved NIC (eth1) with an address and a VLAN over it (vl7), and a
  # veth to the host whose namespace end has an address (`config`), with the
  # nftables firewall.
  {
    module = {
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
      networking.veths.nic = {
        nic = {
          interface = "ve-nic";
          config = addr "10.252.0.2" 30;
        };
        _host.interface = "ve-nic-host";
      };
    };

    tests =
      { cfg, ... }:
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

        # A unit built on an interface with a creator unit (eth1: its move
        # unit; ve-nic: its veth unit) follows the creator unit in place of
        # the device: it starts again when the creator unit does (wantedBy),
        # and stops with it (partOf). It runs only while the creator unit is
        # active (creatorChecks: a condition on the creator unit's runtime
        # directory, + after), and is skipped otherwise: Requisite= would fail
        # it when something else starts it while the creator unit restarts.
        # It never starts the creator unit, nor a namespace that isn't being
        # brought up (requisite on the pre target). Address units stay wanted
        # by the network target too, so it waits for them at bring-up.
        testUnitsFollowCreatorUnits =
          let
            pre = "netns-nic-pre.target";
            move = "netns-nic-move-eth1.service";
            sorted = lib.sort lib.lessThan;
            # The unit's dependency lists, sorted; `after` only for the creator
            # units and the pre target.
            deps =
              u: creators:
              let
                s = cfg.systemd.services."netns-nic-${u}";
              in
              {
                wantedBy = sorted s.wantedBy;
                requisite = h.directive s "Requisite";
                creatorChecks = h.creatorChecks s;
                partOf = h.directive s "PartOf";
                bindsTo = h.directive s "BindsTo";
                after = lib.filter (x: lib.elem x (creators ++ [ pre ])) (h.directive s "After");
              };
          in
          {
            expr = {
              movedAddress = deps "network-addresses-eth1" [ move ];
              vethAddress = deps "network-addresses-ve-nic" [ "veth-nic.service" ];
              vlan = deps "vl7-netdev" [ move ];
            };
            expected = lib.mapAttrs (_: lib.mapAttrs (_: sorted)) {
              movedAddress = {
                wantedBy = [
                  "netns-nic-network.target"
                  move
                ];
                requisite = [ pre ];
                creatorChecks = [ move ];
                partOf = [
                  "netns-nic-networking-scripted.target"
                  move
                ];
                bindsTo = [ "netns@nic.service" ];
                after = [
                  move
                  pre
                ];
              };
              vethAddress = {
                wantedBy = [
                  "netns-nic-network.target"
                  "veth-nic.service"
                ];
                requisite = [ pre ];
                creatorChecks = [ "veth-nic.service" ];
                partOf = [
                  "netns-nic-networking-scripted.target"
                  "veth-nic.service"
                ];
                bindsTo = [ "netns@nic.service" ];
                after = [
                  "veth-nic.service"
                  pre
                ];
              };
              vlan = {
                wantedBy = [
                  "netns-nic-network.target"
                  move
                ];
                requisite = [ pre ];
                creatorChecks = [ move ];
                partOf = [
                  "netns-nic-network.target"
                  "netns-nic-networking-scripted.target"
                  move
                ];
                bindsTo = [ "netns@nic.service" ];
                after = [
                  move
                  pre
                ];
              };
            };
          };
      };
  }

  # br: a bridge (br0) over the ends of a veth to the host (member: ve-s1)
  # and of a veth to ipt (cross), with a VLAN over it (vl9), and a harvested
  # unit started only on demand (manual-br0) built on br0 and ve-s1.
  # ipt: the iptables firewall, and a veth to the host whose ends have an
  # address (`config`). The cross pair's ends both have the default name,
  # ve-cross.
  {
    module = {
      networking.namespaces.br = {
        extraHarvest = [ "manual-.*" ];
        config.systemd.services.manual-br0 = {
          script = "true";
          bindsTo = [
            "br0-netdev.service"
            "sys-subsystem-net-devices-ve\\x2ds1.device"
          ];
          after = [
            "br0-netdev.service"
            "sys-subsystem-net-devices-ve\\x2ds1.device"
          ];
        };
        config.networking = {
          bridges.br0.interfaces = [
            "ve-s1"
            "ve-cross"
          ];
          vlans.vl9 = {
            id = 9;
            interface = "br0";
          };
        };
      };
      networking.namespaces.ipt.config.networking.nftables.enable = false;
      networking.veths = {
        member = {
          br.interface = "ve-s1";
          _host.interface = "ve-s1-host";
        };
        cross = {
          br = { };
          ipt = { };
        };
        ipt = {
          ipt = {
            interface = "ve-ipt";
            config = addr "10.251.0.2" 30;
          };
          _host = {
            interface = "ve-ipt-host";
            config = addr "10.251.0.1" 30;
          };
        };
      };
    };

    tests =
      { cfg, ... }:
      {
        # br0 follows the creator units of its members, as the units in nic
        # follow theirs. Not bindsTo: starting br0 would start the other end's
        # namespace.
        testBridgeFollowsItsMembersCreatorUnits =
          let
            pre = "netns-br-pre.target";
            creators = [
              "veth-member.service"
              "veth-cross.service"
            ];
            sorted = lib.sort lib.lessThan;
            s = cfg.systemd.services.netns-br-br0-netdev;
          in
          {
            expr = {
              wantedBy = sorted s.wantedBy;
              requisite = h.directive s "Requisite";
              creatorChecks = h.creatorChecks s;
              partOf = h.directive s "PartOf";
              bindsTo = h.directive s "BindsTo";
              after = lib.filter (x: lib.elem x (creators ++ [ pre ])) (h.directive s "After");
            };
            expected = lib.mapAttrs (_: sorted) {
              wantedBy = [
                "netns-br-network.target"
                "veth-member.service"
                "veth-cross.service"
              ];
              requisite = [ pre ];
              creatorChecks = creators;
              partOf = [
                "netns-br-network.target"
                "netns-br-networking-scripted.target"
              ]
              ++ creators;
              bindsTo = [ "netns@br.service" ];
              after = creators ++ [ pre ];
            };
          };

        # Upstream binds vl9 (a VLAN over br0) to br0-netdev, but doesn't have
        # it want vl9: when br0 comes back with a veth end, vl9 wouldn't.
        testUnitsBoundToHarvestedUnitsAreWantedByThem = {
          expr = {
            inherit (cfg.systemd.services.netns-br-vl9-netdev) wantedBy;
            bindsTo = h.directive cfg.systemd.services.netns-br-vl9-netdev "BindsTo";
          };
          expected = {
            bindsTo = [
              "netns-br-br0-netdev.service"
              "netns@br.service"
            ];
            wantedBy = [
              "netns-br-network.target"
              "netns-br-br0-netdev.service"
            ];
          };
        };

        # manual-br0 doesn't start with the namespace, so what it's built on
        # doesn't start it either (no wantedBy). It still stops with its
        # creator unit, runs only while it's active, and never starts it.
        testUnitsStartedOnDemandDontFollowStarts = {
          expr = {
            inherit (cfg.systemd.services.netns-br-manual-br0) wantedBy;
            requisite = h.directive cfg.systemd.services.netns-br-manual-br0 "Requisite";
            creatorChecks = h.creatorChecks cfg.systemd.services.netns-br-manual-br0;
            partOf = h.directive cfg.systemd.services.netns-br-manual-br0 "PartOf";
            bindsTo = h.directive cfg.systemd.services.netns-br-manual-br0 "BindsTo";
          };
          expected = {
            wantedBy = [ ];
            requisite = [ "netns-br-pre.target" ];
            creatorChecks = [ "veth-member.service" ];
            partOf = [ "veth-member.service" ];
            bindsTo = [
              "netns-br-br0-netdev.service"
              "netns@br.service"
            ];
          };
        };

        # A pair between namespaces is part of both: each one's start creates
        # it, and either one's stop deletes it. Its ends have the default name.
        testPairBetweenNamespacesBelongsToBoth = {
          expr = {
            inherit (cfg.systemd.services.veth-cross) description bindsTo wantedBy;
          };
          expected = {
            description = "veth ve-cross (netns br) <-> ve-cross (netns ipt)";
            bindsTo = [
              "netns@br.service"
              "netns@ipt.service"
            ];
            wantedBy = [
              "netns-br-pre.target"
              "netns-ipt-pre.target"
            ];
          };
        };

        # An end's `config` lands in the networking.interfaces of where the
        # end is, and an end without one adds nothing there.
        testInterfaceGoesWhereTheEndIs = {
          expr = {
            host = map (a: a.address) cfg.networking.interfaces.ve-ipt-host.ipv4.addresses;
            ns = map (a: a.address) cfg.networking.namespaces.ipt.eval.config.networking.interfaces.ve-ipt.ipv4.addresses;
            hostUnset = cfg.networking.interfaces ? ve-s1-host;
            nsUnset = cfg.networking.namespaces.ipt.eval.config.networking.interfaces ? ve-cross;
          };
          expected = {
            host = [ "10.251.0.1" ];
            ns = [ "10.251.0.2" ];
            hostUnset = false;
            nsUnset = false;
          };
        };
      };
  }

  # tt: a tun interface (virtual), whose upstream netdev unit names a device
  # unit, an interface no unit creates (ext0), with an address, and a
  # harvested unit wanted by /dev/net/tun (tun-user).
  {
    module.networking.namespaces.tt = {
      extraHarvest = [ "tun-.*" ];
      config.systemd.services.tun-user = {
        script = "true";
        wantedBy = [ "dev-net-tun.device" ];
      };
      config.networking.interfaces = {
        tun0 = {
          virtual = true;
          virtualType = "tun";
        };
        ext0 = addr "198.51.100.1" 24;
      };
    };

    tests =
      { cfg, ... }:
      {
        # /dev/net/tun is dropped from every list, so nothing on the host
        # starts tun-user, which only /dev/net/tun pulls in. It mustn't count
        # as starting with the namespace either, or it would be wanted by
        # what it's built on.
        testTunDeviceStartsNothing = {
          expr = (unitsOf cfg "tt").unitsFollowingNsStart ? "tun-user.service";
          expected = false;
        };
      };
  }

  # wgi: a WireGuard interface (wgi1) created in a namespace of its own and
  # moved to the root network namespace, by upstream's name for it, "init".
  {
    module.networking.namespaces.wgi.config.networking.wireguard.interfaces.wgi1 = {
      socketNamespace = "wgi-sock";
      interfaceNamespace = "init";
      ips = [ "10.64.3.2/32" ];
      privateKeyFile = "/run/keys/wgi1";
    };

    tests =
      { cfg, ... }:
      {
        # In a namespace's config, the root network namespace is the
        # namespace. Upstream would move wgi1 to PID 1's network namespace,
        # which is the host's unless the unit has a PID namespace of its own;
        # by name, wgi1 goes to /run/netns/wgi from any PID namespace.
        testWireGuardInitMeansTheNamespace =
          let
            script = cfg.networking.namespaces.wgi.eval.config.systemd.services.wireguard-wgi1.script;
          in
          {
            expr = {
              movesToNamespace = lib.hasInfix ''link set "wgi1" netns "wgi"'' script;
              movesToPid1 = lib.hasInfix ''netns "1"'' script;
            };
            expected = {
              movesToNamespace = true;
              movesToPid1 = false;
            };
          };
      };
  }

  # wgu: WireGuard interfaces with their sockets in another namespace: one the
  # module declares (wgs, for wgu1 and wgu3), and one it doesn't (elsewhere,
  # for wgu2). wgu1 and wgu2 move into wgu itself, and wgu3 stays in wgs.
  {
    module.networking.namespaces = {
      wgs = { };
      wgu.config.networking.wireguard.interfaces = {
        wgu1 = {
          socketNamespace = "wgs";
          interfaceNamespace = "init";
          privateKeyFile = "/run/keys/wgu1";
        };
        wgu2 = {
          socketNamespace = "elsewhere";
          interfaceNamespace = "init";
          privateKeyFile = "/run/keys/wgu2";
        };
        wgu3 = {
          socketNamespace = "wgs";
          privateKeyFile = "/run/keys/wgu3";
        };
      };
    };

    tests =
      { cfg, ... }:
      {
        # A namespace that the interface's unit would create itself (ip netns
        # add in preSetup) is mounted only in the unit's own mount namespace,
        # so only the declared namespace can hold the socket.
        testWireGuardUndeclaredNamespaceIsUnsupported = {
          expr = lib.filter (lib.hasInfix "networking.namespaces doesn't declare") cfg.networking.namespaces.wgu.unsupported;
          expected = [
            "networking.namespaces.wgu.config: networking.wireguard.interfaces.wgu2.socketNamespace names the network namespace \"elsewhere\", which networking.namespaces doesn't declare. The module supports only the namespaces it creates. One that the interface's unit creates itself, such as with ip netns add in preSetup, exists only inside the unit, where nothing else can reach it. Declare it with networking.namespaces.elsewhere, or use \"init\" for this namespace."
          ];
        };

        # wgu1's unit runs ip netns exec wgs, so wgs has to exist first, the
        # socket goes when wgs does, and comes back with it, as for host-level
        # WireGuard with interfaceNamespace.
        testWireGuardOrderedAfterItsSocketNamespace =
          let
            s = cfg.systemd.services.netns-wgu-wireguard-wgu1;
          in
          {
            expr = {
              bindsTo = lib.elem "netns@wgs.service" (h.directive s "BindsTo");
              after = lib.elem "netns@wgs.service" (h.directive s "After");
              wantedBy = lib.elem "netns-wgs-pre.target" s.wantedBy;
            };
            expected = {
              bindsTo = true;
              after = true;
              wantedBy = true;
            };
          };

        # wgu3 isn't moved, so it stays in wgs, where it's created; wgu1 moves
        # into wgu. Only wgu3 is in a namespace other than the one tracking it.
        testWireGuardElsewhereIsUnsupported = {
          expr = lib.filter (lib.hasInfix "ends up in the network namespace") cfg.networking.namespaces.wgu.unsupported;
          expected = [
            "networking.namespaces.wgu.config: networking.wireguard.interfaces.wgu3 ends up in the network namespace \"wgs\" (its socketNamespace), not in this one. The module tracks the interface as this namespace's, so wgs's units can't follow it, and this namespace's units can't reach it. Declare the interface in networking.namespaces.wgs.config instead; its socketNamespace can name this namespace, \"wgu\", to keep its UDP socket here."
          ];
        };
      };
  }

  # wg: a WireGuard interface in its config (wg1), and a host WireGuard
  # interface moved in with interfaceNamespace (wg2), each with an address.
  {
    module = {
      networking.namespaces.wg.config.networking = {
        wireguard.interfaces.wg1 = {
          ips = [ "10.64.1.2/32" ];
          privateKeyFile = "/run/keys/wg1";
        };
        interfaces.wg1 = addr "10.65.1.2" 24;
        interfaces.wg2 = addr "10.65.2.2" 24;
      };
      networking.wireguard.interfaces.wg2 = {
        # Not wireguard: a host that loads the wireguard module would silence
        # the warning warnings.nix tests for.
        type = "amneziawg";
        interfaceNamespace = "wg";
        ips = [ "10.64.2.2/32" ];
        privateKeyFile = "/run/keys/wg2";
      };
    };

    tests =
      { cfg, ... }:
      {
        # WireGuard interfaces have creator units too: the harvested
        # wireguard-wg1 for one in the namespace's config, and the host's
        # wireguard-wg2 for one moved in with interfaceNamespace. Restarting
        # either deletes and recreates the interface.
        testWireGuardAddressUnitsFollowTheirInterface =
          let
            follows =
              u: creator:
              let
                s = cfg.systemd.services."netns-wg-network-addresses-${u}";
              in
              {
                inherit (s) wantedBy;
                requisite = h.directive s "Requisite";
                creatorChecks = h.creatorChecks s;
                partOf = h.directive s "PartOf";
                after = lib.filter (x: x == creator) (h.directive s "After");
              };
          in
          {
            expr = {
              inConfig = follows "wg1" "netns-wg-wireguard-wg1.service";
              moved = follows "wg2" "wireguard-wg2.service";
            };
            expected = {
              inConfig = {
                wantedBy = [
                  "netns-wg-network.target"
                  "netns-wg-wireguard-wg1.service"
                ];
                requisite = [ "netns-wg-pre.target" ];
                creatorChecks = [ "netns-wg-wireguard-wg1.service" ];
                partOf = [
                  "netns-wg-networking-scripted.target"
                  "netns-wg-wireguard-wg1.service"
                ];
                after = [ "netns-wg-wireguard-wg1.service" ];
              };
              moved = {
                wantedBy = [
                  "netns-wg-network.target"
                  "wireguard-wg2.service"
                ];
                requisite = [ "netns-wg-pre.target" ];
                creatorChecks = [ "wireguard-wg2.service" ];
                partOf = [
                  "netns-wg-networking-scripted.target"
                  "wireguard-wg2.service"
                ];
                after = [ "wireguard-wg2.service" ];
              };
            };
          };
      };
  }

  # off: a disabled namespace, with a veth to the host.
  {
    module = {
      networking.namespaces.off.enable = false;
      networking.veths.off = {
        off.interface = "ve-off";
        _host = {
          interface = "ve-off-host";
          config = addr "10.249.0.1" 30;
        };
      };
    };

    tests =
      { cfg, ... }:
      {
        # Like the rest of a disabled namespace, its veths aren't created, and
        # their ends' `config` isn't applied, not even on the host.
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
      };
  }

  # Rules every kind of interface follows, checked on the interfaces of the
  # groups above: a moved NIC and a VLAN over it (nic), veths, a bridge and a
  # VLAN over it (br), a tun and an interface nothing creates (tt), and
  # WireGuard (wg).
  {
    tests =
      { cfg, ... }:
      {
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
                  let
                    unit = cfg.systemd.services."netns-${ns}-${u}";
                  in
                  unit.wantedBy
                  ++ lib.concatMap (h.directive unit) [
                    "Wants"
                    "After"
                    "BindsTo"
                    "Requires"
                    "PartOf"
                    "Requisite"
                  ]
                ) (lib.attrNames cfg.networking.namespaces.${ns}.harvested)
              )
              [
                "tt"
                "nic"
                "br"
                "ipt"
              ]
          );
          expected = [ ];
        };

        # The nested evaluation isn't a container, so upstream ties units to the
        # devices of the interfaces they're built on: eth1's address unit is
        # bound to and wanted by eth1's device, vl7 (a VLAN over eth1) and br0
        # are bound to their members' devices, and tun0's netdev unit to
        # /dev/net/tun. On the host, a device without a creator unit becomes
        # the namespace's network target in wantedBy (ext0's address unit), as
        # upstream does in a container, and is dropped from other lists.
        # /dev/net/tun, which upstream names nowhere in a container, is dropped
        # from every list, wantedBy included (tun-user).
        testDeviceDependenciesAreTranslated =
          let
            nested = ns: u: cfg.networking.namespaces.${ns}.eval.config.systemd.services.${u};
            host = ns: u: cfg.systemd.services."netns-${ns}-${u}";
            eth1 = "sys-subsystem-net-devices-eth1.device";
            ext0 = "sys-subsystem-net-devices-ext0.device";
          in
          {
            expr = {
              nested = {
                addressWantedBy = lib.elem eth1 (nested "nic" "network-addresses-eth1").wantedBy;
                addressBindsTo = lib.elem eth1 (nested "nic" "network-addresses-eth1").bindsTo;
                vlanBindsTo = lib.elem eth1 (nested "nic" "vl7-netdev").bindsTo;
                bridgeBindsTo = lib.elem "sys-subsystem-net-devices-ve\\x2dcross.device" (nested "br" "br0-netdev").bindsTo;
                tunBindsTo = lib.elem "dev-net-tun.device" (nested "tt" "tun0-netdev").bindsTo;
                externalWantedBy = lib.elem ext0 (nested "tt" "network-addresses-ext0").wantedBy;
              };
              host = {
                tunBindsTo = h.directive (host "tt" "tun0-netdev") "BindsTo";
                externalWantedBy = (host "tt" "network-addresses-ext0").wantedBy;
                externalBindsTo = h.directive (host "tt" "network-addresses-ext0") "BindsTo";
                tunWantedBy = (host "tt" "tun-user").wantedBy;
              };
            };
            expected = {
              nested = {
                addressWantedBy = true;
                addressBindsTo = true;
                vlanBindsTo = true;
                bridgeBindsTo = true;
                tunBindsTo = true;
                externalWantedBy = true;
              };
              host = {
                tunBindsTo = [ "netns@tt.service" ];
                externalWantedBy = [ "netns-tt-network.target" ];
                externalBindsTo = [ "netns@tt.service" ];
                tunWantedBy = [ ];
              };
            };
          };

        # Upstream has the address unit of an interface NixOS creates (br0,
        # tun0) wanted by its netdev unit, and, in a container, by
        # network.target too. The namespace's network target wants it as well,
        # so it waits for the addresses at bring-up, as for a veth end's.
        testAddressUnitsOfCreatedInterfacesAreWantedByTheNetworkTarget = {
          expr = {
            bridge = lib.sort lib.lessThan cfg.systemd.services.netns-br-network-addresses-br0.wantedBy;
            tun = lib.sort lib.lessThan cfg.systemd.services.netns-tt-network-addresses-tun0.wantedBy;
          };
          expected = {
            bridge = [
              "netns-br-br0-netdev.service"
              "netns-br-network.target"
            ];
            tun = [
              "netns-tt-network.target"
              "netns-tt-tun0-netdev.service"
            ];
          };
        };

        # Every upstream unit starts with the namespace, so each is started
        # again by what it's built on.
        testUpstreamUnitsStartWithNamespace = {
          expr = lib.concatMap (
            n:
            let
              ns = cfg.networking.namespaces.${n};
              started = (unitsOf cfg n).unitsFollowingNsStart;
            in
            map (u: "${n}: ${u}") (
              lib.filter (u: !(started ? "${u}.service")) (
                lib.attrNames (
                  removeAttrs ns.harvested [
                    "manual-br0"
                    "tun-user"
                  ]
                )
              )
            )
          ) [
            "tt"
            "nic"
            "br"
            "ipt"
            "wg"
          ];
          expected = [ ];
        };

        # Every kind of creator unit has the runtime directory the units built
        # on its interface check, once, even a veth unit with an end in two
        # namespaces (veth-cross). A harvested creator's directory isn't
        # moved under the namespace's per-namespace /run, since the check
        # reads it on the host.
        testCreatorUnitsHaveRuntimeDirectories = {
          expr =
            lib.genAttrs
              [
                "veth-member"
                "veth-cross"
                "netns-nic-move-eth1"
                "netns-wg-wireguard-wg1"
                "wireguard-wg2"
              ]
              (
                u:
                lib.filter (lib.hasPrefix "nixos/netns-creators/") (
                  lib.toList cfg.systemd.services.${u}.serviceConfig.RuntimeDirectory
                )
              );
          expected = {
            veth-member = [ "nixos/netns-creators/veth-member.service" ];
            veth-cross = [ "nixos/netns-creators/veth-cross.service" ];
            netns-nic-move-eth1 = [ "nixos/netns-creators/netns-nic-move-eth1.service" ];
            netns-wg-wireguard-wg1 = [ "nixos/netns-creators/netns-wg-wireguard-wg1.service" ];
            wireguard-wg2 = [ "nixos/netns-creators/wireguard-wg2.service" ];
          };
        };

        # Every creator unit runs after the global sysctls of each namespace it
        # creates an interface in, even host WireGuard (wireguard-wg2), which
        # is ordered after nothing else in the namespace. Otherwise writing
        # `all` reaches an interface only if it already exists.
        testGlobalSysctlsBeforeCreatorUnits = {
          expr = lib.genAttrs [ "nic" "br" "ipt" "wg" ] (
            n: lib.sort lib.lessThan cfg.systemd.services."netns-${n}-sysctl".before
          );
          expected = {
            nic = [
              "netns-nic-move-eth1.service"
              "netns-nic-pre.target"
              "veth-nic.service"
            ];
            br = [
              "netns-br-pre.target"
              "veth-cross.service"
              "veth-member.service"
            ];
            ipt = [
              "netns-ipt-pre.target"
              "veth-cross.service"
              "veth-ipt.service"
            ];
            wg = [
              "netns-wg-pre.target"
              "netns-wg-wireguard-wg1.service"
              "wireguard-wg2.service"
            ];
          };
        };

        # Creator units come up after the namespace's firewall target, which
        # is active while its pre-network units (i.e. the firewall) are,
        # whichever backend loads it: interfaces never exist without its rules.
        # A pair between namespaces waits for both. The creator units name only
        # the target, so a switch of firewall backend doesn't change their
        # unit files and recreate the interfaces. A VM test can't reliably
        # catch an interface coming up first.
        testCreatorUnitsWaitForTheFirewall = {
          expr = {
            creators =
              lib.genAttrs
                [
                  "veth-nic"
                  "netns-nic-move-eth1"
                  "veth-ipt"
                  "veth-cross"
                  "wireguard-wg2"
                ]
                (u: lib.filter (lib.hasInfix "firewall") cfg.systemd.services.${u}.after);
            targets = lib.genAttrs [ "nic" "ipt" ] (
              n:
              let
                t = cfg.systemd.targets."netns-${n}-firewall";
              in
              {
                after = lib.filter (lib.hasPrefix "netns-${n}-") t.after;
                bindsTo = lib.filter (lib.hasPrefix "netns-${n}-") t.bindsTo;
              }
            );
          };
          expected = {
            creators = {
              veth-nic = [ "netns-nic-firewall.target" ];
              netns-nic-move-eth1 = [ "netns-nic-firewall.target" ];
              veth-ipt = [ "netns-ipt-firewall.target" ];
              veth-cross = [
                "netns-br-firewall.target"
                "netns-ipt-firewall.target"
              ];
              wireguard-wg2 = [ "netns-wg-firewall.target" ];
            };
            targets = {
              nic = {
                after = [ "netns-nic-nftables.service" ];
                bindsTo = [ "netns-nic-nftables.service" ];
              };
              ipt = {
                after = [ "netns-ipt-firewall.service" ];
                bindsTo = [ "netns-ipt-firewall.service" ];
              };
            };
          };
        };
      };
  }

  # vbad, vb2 (bad host): veths the module rejects.
  {
    badModule = {
      networking.namespaces.vbad = { };
      networking.namespaces.vb2 = { };
      networking.veths =
        let
          # A pair with an end named `name` in vbad, and the ends in `others`.
          inBad = name: others: { vbad.interface = name; } // others;
        in
        {
          # Names the kernel rejects. Exactly 15 characters is allowed.
          names = inBad "ve-name-too-long" { _host.interface = "ve:colon"; };
          ok15 = inBad "ve-exactly-15ch" { _host.interface = "ve-ok15-host"; };
          # A default name (ve-<pair>) that's too long.
          toolongpairname = {
            vbad = { };
            _host.interface = "ve-tl-host";
          };
          # A name that can't be part of a unit name.
          "bad pair" = inBad "ve-bp" { _host.interface = "ve-bp-host"; };
          # Not two ends.
          one = inBad "ve-one" { };
          three = inBad "ve-t1" {
            _host.interface = "ve-t2";
            vb2.interface = "ve-t3";
          };
          # An end in a namespace that isn't declared.
          ghost = {
            nope.interface = "ve-gh";
            _host.interface = "ve-gh-host";
          };
        };
    };

    tests =
      { bad, ... }:
      {
        testInvalidVethsAreRejected = {
          expr = h.failedWith "networking.veths." bad;
          expected = lib.sort lib.lessThan [
            "networking.veths.names.vbad.interface: \"ve-name-too-long\" ${invalidIfname}"
            "networking.veths.names._host.interface: \"ve:colon\" ${invalidIfname}"
            "networking.veths.toolongpairname.vbad.interface: \"ve-toolongpairname\" ${invalidIfname} It's the default name, ve-<pair>, so set a shorter `interface` or use a shorter pair name."
            "networking.veths.one: a veth has exactly two ends, but this one has 1: vbad."
            "networking.veths.three: a veth has exactly two ends, but this one has 3: _host, vb2, vbad."
            "networking.veths.bad pair: \"bad pair\" isn't a valid pair name: letters, digits, \"_\" and \"-\", starting with a letter or digit, at most 64 characters."
            "networking.veths.ghost.nope: \"nope\" isn't declared in networking.namespaces. An end's attribute name is the namespace it's in, or `_host` for the host. Declare the namespace, or fix the name."
          ];
        };
      };
  }

  # vdup (bad host): two pairs whose host ends share a name (dupa, dupb), and
  # two pairs whose ends in vdup share a name (loopa, loopb).
  {
    badModule = {
      networking.namespaces.vdup = { };
      networking.veths = {
        dupa = {
          vdup.interface = "ve-dupa";
          _host.interface = "ve-dup-host";
        };
        dupb = {
          vdup.interface = "ve-dupb";
          _host.interface = "ve-dup-host";
        };
        loopa = {
          vdup.interface = "ve-loop";
          _host.interface = "ve-loopa-h";
        };
        loopb = {
          vdup.interface = "ve-loop";
          _host.interface = "ve-loopb-h";
        };
      };
    };

    tests =
      { bad, ... }:
      {
        # A pair's unit deletes an interface of each end's name before creating
        # the pair, so two pairs with one end would evaluate, then tear down
        # each other's pair whenever either unit (re)starts.
        testVethEndsClaimedTwiceAreRejected = {
          expr = lib.sort lib.lessThan (
            lib.filter (lib.hasInfix "is an end of more than one veth") (h.failedAssertions bad)
          );
          expected = [
            "ve-dup-host on the host is an end of more than one veth: networking.veths.dupa._host, networking.veths.dupb._host."
            "ve-loop in namespace vdup is an end of more than one veth: networking.veths.loopa.vdup, networking.veths.loopb.vdup."
          ];
        };
      };
  }

  # vmv (bad host): a veth end named like a NIC moved into its namespace.
  {
    badModule = {
      networking.namespaces.vmv.interfaces = [ "eth7" ];
      networking.veths.moved = {
        vmv.interface = "eth7";
        _host.interface = "ve-mv-host";
      };
    };

    tests =
      { bad, ... }:
      {
        # The pair's unit would delete the NIC in the namespace; on the host,
        # the move would take the veth end instead.
        testMovedNicNamedLikeAVethEndIsRejected = {
          expr = h.failedWith "networking.namespaces.vmv.interfaces" bad;
          expected = [
            "networking.namespaces.vmv.interfaces: eth7 is moved in, but it's also the name of a veth end in namespace vmv: networking.veths.moved.vmv.interface."
          ];
        };
      };
  }
]
