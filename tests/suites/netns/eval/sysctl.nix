# Options upstream implements as net.* sysctls in boot.kernel.sysctl, which
# this module applies inside the namespace (sysctl.nix). Whether the values
# arrive there at runtime is the firewall VM test's job; this checks that
# they evaluate and what upstream asks for.
{ lib, h, ... }:
[
  # arp: proxyARP on a veth end (ve-arp), on a bridge (br9) and on a VLAN
  # (ve-arp.5), a key for an interface nothing known creates (lc0), and IPv6
  # off.
  {
    module = {
      networking.veths.arp = {
        arp.interface = "ve-arp";
        _host.interface = "ve-arp-host";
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

  # sglob: a glob key for every interface, a neigh key, and keys the module
  # filters out or leaves unset.
  {
    module = {
      networking.veths.sglob = {
        sglob.interface = "ve-sglob";
        _host.interface = "ve-sglob-host";
      };
      networking.namespaces.sglob = {
        sysctl = {
          "net.ipv4.conf.*.rp_filter" = 2;
          "net.ipv6.neigh.nb0.gc_stale_time" = 30;
          "net.ipv4.tcp_fin_timeout" = null;
          "-net.ipv4.tcp_syn_retries" = 4;
          "net/ipv4/tcp_keepalive_time" = 600;
        };
        config = {
          networking.bridges.br8.interfaces = [ ];
          boot.kernel.sysctl."net.ipv4.tcp_fin_timeout" = 17;
          boot.kernel.sysctl."kernel.yama.ptrace_scope" = 1;
        };
      };
    };

    tests =
      { cfg, ... }:
      let
        applied = cfg.networking.namespaces.sglob.appliedSysctl;
        # The arguments systemd-sysctl gets in unit `u`, without the program
        # and the sysctl file.
        sysctlOptions =
          u:
          lib.pipe cfg.systemd.services.${u}.serviceConfig.ExecStart [
            (lib.splitString " ")
            lib.tail
            lib.init
          ];
      in
      {
        # Keys outside net aren't per namespace, so they're never applied, and
        # null leaves a key the nested config sets unset. A key keeps its "-"
        # (ignore a failure) and its "/" form, which systemd-sysctl reads.
        testAppliedSysctlKeys = {
          expr = {
            tcp = lib.filterAttrs (k: _: lib.hasInfix "tcp_" k) applied;
            outsideNet = lib.filter (k: !lib.hasPrefix "net" (lib.removePrefix "-" k)) (lib.attrNames applied);
          };
          expected = {
            tcp = {
              "-net.ipv4.tcp_syn_retries" = 4;
              "net/ipv4/tcp_keepalive_time" = 600;
            };
            outsideNet = [ ];
          };
        };

        # A glob for every interface gets a unit on each interface a known unit
        # creates, a veth end and a bridge here; systemd-sysctl decides what it
        # matches. A neigh key is per interface too, as on the host.
        testGlobAndNeighKeysArePerInterface = {
          expr = lib.sort lib.lessThan (
            lib.filter (lib.hasPrefix "netns-sglob-sysctl") (lib.attrNames cfg.systemd.services)
          );
          expected = [
            "netns-sglob-sysctl"
            "netns-sglob-sysctl-br8"
            "netns-sglob-sysctl-nb0"
            "netns-sglob-sysctl-ve-sglob"
          ];
        };

        # An interface's unit applies what systemd's udev rule applies when the
        # interface appears on the host. The global unit applies every key.
        testSysctlUnitPrefixes = {
          expr = {
            global = sysctlOptions "netns-sglob-sysctl";
            veth = sysctlOptions "netns-sglob-sysctl-ve-sglob";
          };
          expected = {
            global = [ ];
            veth = [
              ''"--prefix=/net/ipv4/conf/ve-sglob"''
              ''"--prefix=/net/ipv4/neigh/ve-sglob"''
              ''"--prefix=/net/ipv6/conf/ve-sglob"''
              ''"--prefix=/net/ipv6/neigh/ve-sglob"''
            ];
          };
        };
      };
  }

  # sbad (bad host): a sysctl outside net in the sysctl option.
  {
    badModule = {
      networking.namespaces.sbad.sysctl."kernel.yama.ptrace_scope" = 3;
    };

    tests =
      { bad, ... }:
      {
        # A sysctl outside net is shared by the whole host, so setting it
        # inside a namespace would change it for the host.
        testNonNetSysctlFails = {
          expr = h.failedWith "networking.namespaces.sbad.sysctl" bad;
          expected = [
            "networking.namespaces.sbad.sysctl sets kernel.yama.ptrace_scope, but only net.* sysctls belong to a network namespace. Any other sysctl is shared by the whole host, so setting it inside the namespace would change it for the host too. To set it for the host, use boot.kernel.sysctl."
          ];
        };
      };
  }
]
