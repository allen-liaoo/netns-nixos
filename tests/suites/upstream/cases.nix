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
#   h.unsupported { adjust?, warnings }        unsupported: the module reports
#                                              it with exactly these warnings,
#                                              and the test fails
#   h.rejected { adjust?, assertions }         rejected: the module refuses the
#                                              configuration with exactly
#                                              these assertions, so the test
#                                              can't be evaluated
#   h.knownIssue { adjust?, checks, reason,    known-issue: the test fails, for
#     warnings? }                              a reason the module can't see;
#                                              warnings are any it gets anyway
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
# module warns about, an h.unsupported or h.knownIssue case whose warnings
# differ from the ones it lists, or an h.rejected case whose failed
# assertions differ from the ones it lists), or if the entries here and the
# catalog's cases differ. Any other case that
# fails an assertion can't be built, so its run errors unexpectedly.
{ h }:
let
  a = h.adjust;
  # The module's messages (modules/netns/lib/limitations.nix). `sut msg` is
  # one as the harness's namespace, sut, gets it.
  m = h.messages;
  sut = h.inNamespace "sut";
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
    assertions = [ (sut m.rejected.firewalldBackend) ];
  };
  firewall-nftables = h.works {
    adjust = [
      a.host-users
      a.host-firewall
      a.firewall-not-required
    ];
  };

  # nixos/tests/hostname.nix
  hostname =
    let
      hostNameIgnored = h.unsupported {
        adjust = [ a.host-users ];
        warnings = [ (sut (m.unsupported.hostNameIgnored { hostName = "machine"; })) ];
      };
    in
    {
      explicitDomain = hostNameIgnored;
      noExplicitDomain = hostNameIgnored;
    };

  # nixos/tests/ifstate/
  ifstate =
    let
      ifstate = h.rejected { assertions = [ (sut m.rejected.ifstateEnabled) ]; };
      ifstateWithInitrd = h.rejected {
        assertions = [
          (sut m.rejected.ifstateEnabled)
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
  jool = {
    nat64 = h.works {
      adjust = [
        a.host-kernel-module-packages
        a.host-tools
      ];
    };
    siit = h.works { adjust = [ a.host-kernel-module-packages ]; };
  };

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
      useNetworkd = h.rejected { assertions = [ (sut m.rejected.useNetworkd) ]; };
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
        warnings = [ (sut m.unsupported.wlanInterfaces) ];
      };
    };
  networking.scripted = {
    bond = h.works { };
    bridge = h.works {
      ignoreWarnings = {
        checks = "A bridge over the router's two NICs: every machine pings every other through it.";
        warnings = [
          (sut (
            m.unsupported.interfaceNotInNamespace {
              options = [ "networking.interfaces.eth1" ];
              interface = "eth1";
            }
          ))
          (sut (
            m.unsupported.interfaceNotInNamespace {
              options = [ "networking.interfaces.eth2" ];
              interface = "eth2";
            }
          ))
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
      warnings = [ (sut (m.unsupported.hostNameIgnored { hostName = "client"; })) ];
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
    dynamicInterface = h.unsupported {
      warnings = [
        (sut (
          m.unsupported.interfaceNotInNamespace {
            options = [ "networking.interfaces.usb0" ];
            interface = "usb0";
          }
        ))
      ];
    };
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
      warnings = [ (sut (m.unsupported.systemdNetworkLink { link = "50-foo"; })) ];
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
    virtual = h.unsupported {
      warnings = [
        (sut (m.unsupported.udevSettingsOnCreatedInterface { interface = "tap0"; }))
        (sut (m.unsupported.udevSettingsOnCreatedInterface { interface = "tun0"; }))
      ];
    };
    vlan = h.works { adjust = [ a.move-eth0 ]; };
    vlan-ping = h.works { };
    wlanInterface = h.unsupported {
      adjust = [ a.host-users ];
      warnings = [ (sut m.unsupported.wlanInterfaces) ];
    };
  };

  # nixos/tests/networking/networkmanager.nix
  networking.networkmanager =
    let
      networkmanager = h.rejected { assertions = [ (sut m.rejected.networkmanagerEnabled) ]; };
      # These also set networking.useNetworkd.
      withNetworkd = h.rejected {
        assertions = [
          (sut m.rejected.networkmanagerEnabled)
          (sut m.rejected.useNetworkd)
        ];
      };
      # These also set networking.useNetworkd, and enable wpa_supplicant for
      # EAP.
      withNetworkdAndWireless = h.rejected {
        assertions = [
          (sut m.rejected.networkmanagerEnabled)
          (sut m.rejected.useNetworkd)
          (sut m.rejected.wirelessEnabled)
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
    warnings = [ (sut m.unsupported.proxyEnvVars) ];
  };

  # nixos/tests/openvswitch.nix
  openvswitch = h.rejected {
    assertions = [
      (sut m.rejected.useNetworkd)
      (sut m.rejected.vswitches)
    ];
  };

  # nixos/tests/rstp.nix
  rstp = h.rejected { assertions = [ (sut (m.rejected.bridgeRstp { bridge = "br0"; })) ]; };

  # nixos/tests/rxe.nix
  rxe = h.untriaged;

  # nixos/tests/ucarp.nix
  ucarp = h.works { adjust = [ a.host-users ]; };

  # nixos/tests/wireguard/
  wireguard =
    let
      # These also set networking.useNetworkd.
      wgQuick = h.rejected {
        assertions = [
          (sut m.rejected.wgQuickInterfaces)
          (sut m.rejected.useNetworkd)
        ];
      };
      wireguardNetworkd = h.rejected { assertions = [ (sut m.rejected.wireguardUseNetworkd) ]; };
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
        warnings = [
          (sut (
            m.unsupported.wireguardUndeclaredNamespace {
              interface = "wg0";
              option = "socketNamespace";
              namespace = "foo";
            }
          ))
          (sut (
            m.unsupported.wireguardUndeclaredNamespace {
              interface = "wg0";
              option = "interfaceNamespace";
              namespace = "bar";
            }
          ))
        ];
      };
      wireguard-networkd-linux-latest = wireguardNetworkd;
      wireguard-wg-quick-linux-latest = wgQuick;
      wireguard-wg-quick-nftables-linux-latest = wgQuick;
    };

  # nixos/tests/wpa_supplicant.nix
  wpa_supplicant =
    let
      wireless = h.rejected { assertions = [ (sut m.rejected.wirelessEnabled) ]; };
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
