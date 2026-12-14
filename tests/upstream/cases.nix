# Every upstream case in coverage, like nixos/tests/all-tests.nix: one
# entry per pkgs.nixosTests case, whose attribute path is the case's id and
# selects the test.
#
# A test is in coverage if its subject is a networking.* option, whether the
# namespace's configuration implements it (harvestFiles,
# modules/netns/lib/harvest.nix) or not, including options that configure a
# tool (networking.ucarp, networking.wireless). A test whose subject is a
# services.* option (tinc) isn't: users attach such a service to a namespace
# with networkNamespace. Tests whose features don't work in a namespace stay,
# so they show up with 0% coverage.
#
# Each top-level attribute takes in a whole pkgs.nixosTests attribute: every
# test below it needs an entry, so catalog generation (../catalog) fails
# when a nixpkgs bump adds one, until it's listed. Tests without nodes
# (a variant's placeholder) aren't cases, and of tests run per kernel, only
# the linux-latest variant is.
#
# Entries are written with `h` (lib/case.nix):
#
#   h.pass { adjust?, ignoreWarnings? }   expected to pass
#   h.fail { adjust?, because }           expected to fail, because
#     h.unsupported                         the module reports it unsupported
#     h.known { checks, reason }            of what the test script does
#   h.untriaged                           not worked through yet, so not run;
#                                         covers every case below it
#
# `adjust` lists the adjustments (adjustments.nix) the case runs with.
# Everything else the harness does is the same for every case
# (harness.nix); `upstreamTests.explain.<id>` shows what that amounts to
# for one case: per node, the NICs moved into the namespace, and its
# harvested and attached services.
#
# Evaluation fails if an expectation doesn't hold (h.pass for a case the
# module warns about, or h.fail { because = h.unsupported; } for one it no
# longer does), or if the entries here and the catalog's cases differ.
{ h }:
let
  a = h.adjust;
in
{
  # nixos/tests/containers-macvlans.nix
  containers-macvlans = h.untriaged;

  # nixos/tests/firewall.nix
  firewall = h.pass {
    adjust = [
      a.host-users
      a.host-firewall
      a.firewall-not-required
    ];
  };
  firewall-firewalld = h.fail {
    adjust = [
      a.host-users
      a.firewall-not-required
    ];
    because = h.unsupported;
  };
  firewall-nftables = h.pass {
    adjust = [
      a.host-users
      a.host-firewall
      a.firewall-not-required
    ];
  };

  # nixos/tests/hostname.nix
  hostname = {
    explicitDomain = h.fail {
      adjust = [ a.host-users ];
      because = h.unsupported;
    };
    noExplicitDomain = h.fail {
      adjust = [ a.host-users ];
      because = h.unsupported;
    };
  };

  # nixos/tests/ifstate/
  ifstate = h.untriaged;

  # nixos/tests/ipv6.nix
  ipv6 = h.pass { adjust = [ a.host-users ]; };

  # nixos/tests/jool.nix
  jool = h.untriaged;

  # nixos/tests/nat.nix
  nat = {
    firewall = h.pass {
      adjust = [
        a.host-tools
        a.firewall-not-required
      ];
    };
    standalone = h.pass { adjust = [ a.host-tools ]; };
    nftables = {
      firewall = h.pass { adjust = [ a.firewall-not-required ]; };
      standalone = h.pass { adjust = [ a.firewall-not-required ]; };
    };
  };

  # nixos/tests/networking/networkd-and-scripted.nix
  networking.networkd = h.untriaged;
  networking.scripted = {
    bond = h.pass { };
    bridge = h.pass {
      ignoreWarnings = {
        checks = "A bridge over the router's two NICs: every machine pings every other through it.";
        warnings = [
          "networking.namespaces.sut.config: networking.interfaces.eth1: eth1 is configured but isn't in the namespace"
          "networking.namespaces.sut.config: networking.interfaces.eth2: eth2 is configured but isn't in the namespace"
        ];
        why = ''
          The router's config still mentions eth1 and eth2 (to clear their addresses), left over from
          before upstream renamed its NICs to enp1s0 and enp2s0. No such interfaces exist, in a
          namespace or not. On a host, their setup units wait for them forever; in a namespace, they
          fail. Either way they're unused, and the bridge is built over enp1s0 and enp2s0.
        '';
      };
    };
    caseSensitiveRenaming = h.pass { };
    dhcpDefault = h.pass { adjust = [ a.host-users ]; };
    dhcpHostname = h.fail {
      adjust = [ a.host-users ];
      because = h.unsupported;
    };
    dhcpOneIf = h.pass {
      adjust = [
        a.host-users
        a.host-nic-mtu
      ];
    };
    dhcpReadGroup = h.pass {
      adjust = [
        a.host-users
        a.host-tools
      ];
    };
    dhcpSimple = h.fail {
      adjust = [ a.host-users ];
      because = h.known {
        checks = "dhcpcd gets addresses on both NICs and the nameservers the router offers (resolvconf -l), and both VLANs reach the router.";
        reason = "Nameservers learned by DHCP aren't published from a namespace.";
      };
    };
    dynamicInterface = h.fail { because = h.unsupported; };
    fou = h.pass { adjust = [ a.host-kernel-modules ]; };
    gre = h.pass { };
    ipip = h.pass { };
    ipip-4in6 = h.pass { };
    ipvlan = h.pass { };
    # The module already warns about this test today, because it warns about
    # every user .link file. This keeps the test an expected failure once
    # that warning covers only interfaces created inside the namespace.
    link = h.fail {
      because = h.known {
        checks = "A .link file sets the MTU of an interface the test script creates (foo).";
        reason = "udev never applies .link files to interfaces created inside a namespace.";
      };
    };
    loopback = h.pass { };
    macvlan = h.pass { adjust = [ a.host-users ]; };
    naughtyInterfaceNames = h.pass { adjust = [ a.host-users ]; };
    privacy = h.pass { adjust = [ a.host-users ]; };
    routeType = h.pass { };
    routes = h.pass { adjust = [ a.move-eth0 ]; };
    sit-6in4 = h.pass { };
    sit-fou = h.pass { adjust = [ a.host-kernel-modules ]; };
    static = h.pass { };
    virtual = h.fail { because = h.unsupported; };
    vlan = h.pass { adjust = [ a.move-eth0 ]; };
    vlan-ping = h.pass { };
    wlanInterface = h.fail {
      adjust = [ a.host-users ];
      because = h.unsupported;
    };
  };

  # nixos/tests/networking/networkmanager.nix
  networking.networkmanager = h.untriaged;

  # nixos/tests/networking-proxy.nix
  networkingProxy = h.fail {
    adjust = [ a.host-users ];
    because = h.unsupported;
  };

  # nixos/tests/openvswitch.nix
  openvswitch = h.untriaged;

  # nixos/tests/rstp.nix
  rstp = h.untriaged;

  # nixos/tests/rxe.nix
  rxe = h.untriaged;

  # nixos/tests/ucarp.nix
  ucarp = h.untriaged;

  # nixos/tests/wireguard/
  wireguard = h.untriaged;

  # nixos/tests/wpa_supplicant.nix
  wpa_supplicant = h.untriaged;
}
