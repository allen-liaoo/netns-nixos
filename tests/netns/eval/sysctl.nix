# Options upstream implements as net.* sysctls in boot.kernel.sysctl, which
# this module applies inside the namespace (sysctl.nix). Whether the values
# arrive there at runtime is the firewall VM test's job; this checks that
# they evaluate and what upstream asks for.
#
# arp: proxyARP on a veth end (ve-arp), on a bridge (br9) and on a VLAN
# (ve-arp.5), a key for an interface nothing known creates (lc0), and IPv6
# off.
{ lib, h, ... }:
{
  module = {
    networking.veths.arp = {
      ve-arp.namespace = "arp";
      ve-arp-host = { };
    };
    networking.namespaces.arp = {
      sysctl."net.ipv4.conf.lc0.rp_filter" = 2;
      config.networking = {
        interfaces.ve-arp.proxyARP = true;
        bridges.br9.interfaces = [ ];
        interfaces.br9.proxyARP = true;
        vlans."ve-arp.5" = {
          id = 5;
          interface = "ve-arp";
        };
        interfaces."ve-arp.5".proxyARP = true;
        enableIPv6 = false;
      };
    };
  };

  tests =
    { cfg, ... }:
    let
      sysctl = cfg.networking.namespaces.arp.eval.config.boot.kernel.sysctl;
    in
    {
      # proxyARP also turns on IPv4 forwarding. The namespace's own default
      # turns it off (a new namespace copies the host's), and must give way,
      # or the two definitions conflict.
      testProxyArpAndIPv6Sysctls = {
        expr = lib.getAttrs [
          "net.ipv4.conf.ve-arp.proxy_arp"
          "net.ipv4.conf.all.forwarding"
          "net.ipv6.conf.all.disable_ipv6"
          "net.ipv6.conf.default.disable_ipv6"
        ] sysctl;
        expected = {
          "net.ipv4.conf.ve-arp.proxy_arp" = true;
          "net.ipv4.conf.all.forwarding" = true;
          "net.ipv6.conf.all.disable_ipv6" = true;
          "net.ipv6.conf.default.disable_ipv6" = true;
        };
      };

      # Each interface's keys are applied by a unit of its own, which
      # follows the interface like a harvested unit built on it: its creator
      # unit for a veth end, the netdev unit NixOS creates it with for a
      # bridge or VLAN. Global keys stay in netns-arp-sysctl. The VLAN's
      # key names it ve-arp/5; its unit names it ve-arp.5.
      testInterfaceSysctlsFollowTheirInterface =
        let
          sorted = lib.sort lib.lessThan;
          deps =
            u:
            lib.mapAttrs (_: sorted) {
              inherit (cfg.systemd.services.${u})
                wantedBy
                requisite
                partOf
                bindsTo
                ;
              creatorChecks = h.creatorChecks cfg.systemd.services.${u};
            };
        in
        {
          expr = {
            units = sorted (lib.filter (lib.hasPrefix "netns-arp-sysctl") (lib.attrNames cfg.systemd.services));
            veth = deps "netns-arp-sysctl-ve-arp";
            bridge = deps "netns-arp-sysctl-br9";
            vlan = deps "netns-arp-sysctl-ve-arp.5";
            unknown = deps "netns-arp-sysctl-lc0";
          };
          expected = lib.mapAttrs (n: v: if n == "units" then v else lib.mapAttrs (_: sorted) v) {
            units = [
              "netns-arp-sysctl"
              "netns-arp-sysctl-br9"
              "netns-arp-sysctl-lc0"
              "netns-arp-sysctl-ve-arp"
              "netns-arp-sysctl-ve-arp.5"
            ];
            veth = {
              wantedBy = [
                "netns-arp-network.target"
                "veth-arp.service"
              ];
              requisite = [ "netns-arp-pre.target" ];
              creatorChecks = [ "veth-arp.service" ];
              partOf = [ "veth-arp.service" ];
              bindsTo = [ "netns@arp.service" ];
            };
            bridge = {
              wantedBy = [
                "netns-arp-network.target"
                "netns-arp-br9-netdev.service"
              ];
              requisite = [ ];
              creatorChecks = [ ];
              partOf = [ ];
              bindsTo = [
                "netns@arp.service"
                "netns-arp-br9-netdev.service"
              ];
            };
            vlan = {
              wantedBy = [
                "netns-arp-network.target"
                "netns-arp-ve-arp.5-netdev.service"
              ];
              requisite = [ ];
              creatorChecks = [ ];
              partOf = [ ];
              bindsTo = [
                "netns@arp.service"
                "netns-arp-ve-arp.5-netdev.service"
              ];
            };
            unknown = {
              wantedBy = [ "netns-arp-network.target" ];
              requisite = [ ];
              creatorChecks = [ ];
              partOf = [ ];
              bindsTo = [ "netns@arp.service" ];
            };
          };
        };
    };
}
