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
# module warns about, h.unsupported for one it no longer warns about, or an
# h.rejected case whose failed assertions differ from the ones it lists), or
# if the entries here and the catalog's cases differ. Any other case that
# fails an assertion can't be built, so its run errors unexpectedly.
{ h }:
let
  a = h.adjust;
  # The messages of the assertions the module refuses configuration with
  # (modules/netns/lib/limitations.nix), as the harness's namespace gets them.
  refused = {
    useNetworkd = "networking.namespaces.sut.config: networking.useNetworkd is true, but systemd-networkd can't run in a namespace: it's a single system-wide daemon. None of the namespace's interfaces would be configured. Set networking.useNetworkd to false in the namespace's config; the host can still use systemd-networkd.";
    wireguardNetworkd = "networking.namespaces.sut.config: networking.wireguard.useNetworkd is true, but systemd-networkd can't run in a namespace: it's a single system-wide daemon. None of the namespace's WireGuard interfaces would be created. Set networking.wireguard.useNetworkd to false in the namespace's config.";
    firewalld = "networking.namespaces.sut.config: networking.firewall.backend is \"firewalld\", but firewalld can't run in a namespace: it's a single system-wide daemon with a fixed D-Bus name, configured in the host's /etc/firewalld. The namespace would have no firewall. Set networking.firewall.backend to \"nftables\" or \"iptables\".";
    vswitches = "networking.namespaces.sut.config: networking.vswitches needs Open vSwitch, but Open vSwitch can't run in a namespace: its daemon is a single system-wide one. Run Open vSwitch on the host, and move its ports into the namespace with networking.namespaces.<name>.interfaces.";
    rstpOnBr0 = "networking.namespaces.sut.config: networking.bridges.br0.rstp is true, but RSTP needs mstpd, which can't run in a namespace: it's a single system-wide daemon with no notion of namespaces. br0 would be tied to the host's mstpd, or fail to come up without one. Set networking.bridges.br0.rstp to false in the namespace's config.";
    networkmanager = "networking.namespaces.sut.config: networking.networkmanager.enable is true, but NetworkManager can't run in a namespace: it's a single system-wide daemon with a fixed D-Bus name. None of the namespace's interfaces would be configured. Configure them with NixOS's scripted networking options, such as networking.interfaces, in the namespace's config; the host can still use NetworkManager.";
    ifstate = "networking.namespaces.sut.config: networking.ifstate.enable is true, but IfState doesn't run in a namespace: the module doesn't move its service into the namespace. None of the namespace's interfaces would be configured. Configure them with NixOS's scripted networking options, such as networking.interfaces, in the namespace's config.";
    wgQuick = "networking.namespaces.sut.config: networking.wg-quick.interfaces is set, but wg-quick doesn't run in a namespace: the module doesn't move its services into the namespace, and its dns option would change the host's resolv.conf. None of these WireGuard interfaces would be created. Use networking.wireguard.interfaces in the namespace's config instead.";
    wireless = "networking.namespaces.sut.config: networking.wireless.enable is true, but wpa_supplicant doesn't run in a namespace: it hard-codes paths under /run/wpa_supplicant and has a single D-Bus name. No wireless interface in the namespace would connect. Keep networking.wireless in the host's configuration.";
  };
  # Upstream's assertion that IfState in initrd comes with IfState in stage 2.
  # A host with IfState in initrd fails it once networking.ifstate moves into
  # a namespace's config.
  ifstateInitrdWithoutStage2 = "If IfState is used in initrd, it should also be used for the stage 2 system (networking.ifstate), as initrd IfState does not clean up the network stack like it was before after execution.";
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
    assertions = [ refused.firewalld ];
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
  ifstate =
    let
      ifstate = h.rejected { assertions = [ refused.ifstate ]; };
      ifstateWithInitrd = h.rejected {
        assertions = [
          refused.ifstate
          ifstateInitrdWithoutStage2
        ];
      };
    in
    {
      initrd = ifstateWithInitrd;
      initrd-partial-broken-config = ifstateWithInitrd;
      initrd-wireguard = ifstateWithInitrd;
      partial-broken-config = ifstate;
      ping = ifstate;
      wireguard = ifstate;
    };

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
      useNetworkd = h.rejected { assertions = [ refused.useNetworkd ]; };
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
  networking.networkmanager =
    let
      networkmanager = h.rejected { assertions = [ refused.networkmanager ]; };
      # These also set networking.useNetworkd.
      withNetworkd = h.rejected {
        assertions = [
          refused.networkmanager
          refused.useNetworkd
        ];
      };
      # These also set networking.useNetworkd, and enable wpa_supplicant for
      # EAP.
      withNetworkdAndWireless = h.rejected {
        assertions = [
          refused.networkmanager
          refused.useNetworkd
          refused.wireless
        ];
      };
    in
    {
      auto = withNetworkd;
      dispatcherScripts = networkmanager;
      dns = withNetworkd;
      eap = withNetworkdAndWireless;
      eapFiles = withNetworkdAndWireless;
      eapPkcs11 = withNetworkdAndWireless;
      envsubst = networkmanager;
      startup = networkmanager;
      static = withNetworkd;
    };

  # nixos/tests/networking-proxy.nix
  networkingProxy = h.unsupported {
    adjust = [ a.host-users ];
  };

  # nixos/tests/openvswitch.nix
  openvswitch = h.rejected {
    assertions = [
      refused.useNetworkd
      refused.vswitches
    ];
  };

  # nixos/tests/rstp.nix
  rstp = h.rejected { assertions = [ refused.rstpOnBr0 ]; };

  # nixos/tests/rxe.nix
  rxe = h.untriaged;

  # nixos/tests/ucarp.nix
  ucarp = h.untriaged;

  # nixos/tests/wireguard/
  wireguard =
    let
      # These also set networking.useNetworkd.
      wgQuick = h.rejected {
        assertions = [
          refused.wgQuick
          refused.useNetworkd
        ];
      };
      wireguardNetworkd = h.rejected { assertions = [ refused.wireguardNetworkd ]; };
    in
    {
      wireguard-amneziawg-linux-latest = h.works {
        adjust = [ a.host-kernel-module-packages ];
      };
      wireguard-amneziawg-quick-linux-latest = wgQuick;
      wireguard-basic-linux-latest = h.works { };
      # Untriaged: the harness passes upstream's script rendered against the
      # original nodes (harness.nix, stage 3). The script runs
      #   ${nodes.client.system.build.toplevel}/specialisation/update-hosts/bin/switch-to-configuration test
      # with `nodes` being the original nodes, so it switches to upstream's own
      # client system, which stops the namespace and the test's shell. The
      # case also changes networking.extraHosts in the namespace's config,
      # which the namespace's services don't read: they use the host's
      # /etc/hosts.
      wireguard-dynamic-refresh-linux-latest = h.untriaged;
      wireguard-dynamic-refresh-networkd-linux-latest = wireguardNetworkd;
      wireguard-generated-linux-latest = h.works {
        adjust = [
          a.host-users
          a.host-tools
        ];
      };
      wireguard-namespaces-linux-latest = h.unsupported {
        adjust = [ a.host-users ];
      };
      wireguard-networkd-linux-latest = wireguardNetworkd;
      wireguard-wg-quick-linux-latest = wgQuick;
      wireguard-wg-quick-nftables-linux-latest = wgQuick;
    };

  # nixos/tests/wpa_supplicant.nix
  wpa_supplicant =
    let
      wireless = h.rejected { assertions = [ refused.wireless ]; };
    in
    {
      basic = wireless;
      bssidGuard = wireless;
      imperative = wireless;
      legacy = wireless;
      mixedUsingSae = wireless;
      mixedUsingWpa2 = wireless;
      mixedUsingWpa2Psk = wireless;
      saeOnly = wireless;
    };
}
