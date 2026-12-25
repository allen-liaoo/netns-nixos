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
#   h.works { adjust?, ignoreWarnings? }       works: the test passes
#                                              (works-anyway with ignoreWarnings)
#   h.unsupported { adjust? }                  unsupported: the module reports
#                                              it, and the test fails
#   h.rejected { adjust?, assertions }         rejected: the module refuses the
#                                              configuration with exactly
#                                              these assertions, so the test
#                                              can't be evaluated
#   h.knownIssue { adjust?, checks, reason }   known-issue: the test fails, for
#                                              a reason the module can't see
#   h.untriaged                                not worked through yet, so not
#                                              run; covers every case below it
#
# `adjust` lists the adjustments (adjustments.nix) the case runs with.
# Everything else the harness does is the same for every case
# (harness.nix); `upstreamTests.explain.<id>` shows what that amounts to
# for one case: per node, the NICs moved into the namespace, and its
# harvested and attached services.
#
# Evaluation fails if an expectation doesn't hold (h.works for a case the
# module warns about, h.unsupported for one it no longer warns about, a
# case other than h.rejected that fails an assertion, or an h.rejected case
# whose failed assertions differ from the ones it lists), or if the entries
# here and the catalog's cases differ.
{ h }:
let
  a = h.adjust;
in
{
  # nixos/tests/containers-macvlans.nix
  containers-macvlans = h.untriaged;

  # nixos/tests/firewall.nix
  firewall = h.works {
    adjust = [
      a.host-users
      a.host-firewall
      a.firewall-not-required
    ];
  };
  firewall-firewalld = h.rejected {
    adjust = [ a.host-nftables ];
    assertions = [
      "networking.namespaces.sut.config: networking.firewall.backend is \"firewalld\", but firewalld can't run in a namespace: it's a single system-wide daemon with a fixed D-Bus name, configured in the host's /etc/firewalld. The namespace would have no firewall. Set networking.firewall.backend to \"nftables\" or \"iptables\"."
    ];
  };
  firewall-nftables = h.works {
    adjust = [
      a.host-users
      a.host-firewall
      a.firewall-not-required
    ];
  };

  # nixos/tests/hostname.nix
  hostname = {
    explicitDomain = h.unsupported {
      adjust = [ a.host-users ];
    };
    noExplicitDomain = h.unsupported {
      adjust = [ a.host-users ];
    };
  };

  # nixos/tests/ifstate/
  ifstate = h.untriaged;

  # nixos/tests/ipv6.nix
  ipv6 = h.works { adjust = [ a.host-users ]; };

  # nixos/tests/jool.nix
  jool = h.untriaged;

  # nixos/tests/nat.nix
  nat = {
    firewall = h.works {
      adjust = [
        a.host-tools
        a.firewall-not-required
      ];
    };
    standalone = h.works { adjust = [ a.host-tools ]; };
    nftables = {
      firewall = h.works { adjust = [ a.firewall-not-required ]; };
      standalone = h.works { adjust = [ a.firewall-not-required ]; };
    };
  };

  # nixos/tests/networking/networkd-and-scripted.nix
  networking.networkd =
    let
      # Every case that sets networking.useNetworkd, which the module refuses.
      useNetworkd = h.rejected {
        assertions = [
          "networking.namespaces.sut.config: networking.useNetworkd is true, but systemd-networkd can't run in a namespace: it's a single system-wide daemon. None of the namespace's interfaces would be configured. Set networking.useNetworkd to false in the namespace's config; the host can still use systemd-networkd."
        ];
      };
    in
    {
      bond = useNetworkd;
      bridge = useNetworkd;
      caseSensitiveRenaming = useNetworkd;
      dhcpDefault = useNetworkd;
      dhcpHostname = useNetworkd;
      dhcpOneIf = useNetworkd;
      dhcpSimple = useNetworkd;
      dynamicInterface = useNetworkd;
      fou = useNetworkd;
      gre = useNetworkd;
      ipip = useNetworkd;
      ipip-4in6 = useNetworkd;
      ipvlan = useNetworkd;
      link = useNetworkd;
      loopback = useNetworkd;
      macvlan = useNetworkd;
      naughtyInterfaceNames = useNetworkd;
      privacy = useNetworkd;
      rename = useNetworkd;
      routes = useNetworkd;
      routeType = useNetworkd;
      sit-6in4 = useNetworkd;
      sit-fou = useNetworkd;
      static = useNetworkd;
      virtual = useNetworkd;
      vlan = useNetworkd;
      # Upstream left useNetworkd commented out, so this is scripted.vlan-ping.
      vlan-ping = h.works { };
      # Doesn't set useNetworkd, so this is scripted.wlanInterface.
      wlanInterface = h.unsupported {
        adjust = [ a.host-users ];
      };
    };
  networking.scripted = {
    bond = h.works { };
    bridge = h.works {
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
    caseSensitiveRenaming = h.works { };
    dhcpDefault = h.works { adjust = [ a.host-users ]; };
    dhcpHostname = h.unsupported {
      adjust = [ a.host-users ];
    };
    dhcpOneIf = h.works {
      adjust = [
        a.host-users
        a.host-nic-mtu
      ];
    };
    dhcpReadGroup = h.works {
      adjust = [
        a.host-users
        a.host-tools
      ];
    };
    dhcpSimple = h.knownIssue {
      adjust = [ a.host-users ];
      checks = "dhcpcd gets addresses on both NICs and the nameservers the router offers (resolvconf -l), and both VLANs reach the router.";
      reason = "Nameservers learned by DHCP aren't published from a namespace.";
    };
    dynamicInterface = h.unsupported { };
    fou = h.works { adjust = [ a.host-kernel-modules ]; };
    gre = h.works { };
    ipip = h.works { };
    ipip-4in6 = h.works { };
    ipvlan = h.works { };
    # The module already warns about this test today, because it warns about
    # every user .link file. This keeps the test a known issue once
    # that warning covers only interfaces created inside the namespace.
    link = h.knownIssue {
      checks = "A .link file sets the MTU of an interface the test script creates (foo).";
      reason = "udev never applies .link files to interfaces created inside a namespace.";
    };
    loopback = h.works { };
    macvlan = h.works { adjust = [ a.host-users ]; };
    naughtyInterfaceNames = h.works { adjust = [ a.host-users ]; };
    privacy = h.works { adjust = [ a.host-users ]; };
    routeType = h.works { };
    routes = h.works { adjust = [ a.move-eth0 ]; };
    sit-6in4 = h.works { };
    sit-fou = h.works { adjust = [ a.host-kernel-modules ]; };
    static = h.works { };
    virtual = h.unsupported { };
    vlan = h.works { adjust = [ a.move-eth0 ]; };
    vlan-ping = h.works { };
    wlanInterface = h.unsupported {
      adjust = [ a.host-users ];
    };
  };

  # nixos/tests/networking/networkmanager.nix
  networking.networkmanager = h.untriaged;

  # nixos/tests/networking-proxy.nix
  networkingProxy = h.unsupported {
    adjust = [ a.host-users ];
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
