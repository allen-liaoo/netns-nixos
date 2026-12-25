# What networking.namespaces.<name>.killSwitch becomes in the namespace's
# nftables, and the configurations it reports. Whether it blocks traffic is
# the VM test's job (tests/suites/netns-extras/vm/kill-switch.nix).
{ lib, h }:
[
  # ks: a kill switch with IPv4 and IPv6 exceptions.
  {
    module.networking.namespaces.ks.killSwitch = {
      interfaces = [ "wg0" ];
      allowedEgress = [
        "192.168.1.0/24"
        "fd00::/8"
      ];
    };

    tests =
      { cfg, ... }:
      let
        table = cfg.networking.namespaces.ks.eval.config.networking.nftables.tables.kill-switch;
        # The lines of the table's content, without indentation or empty lines.
        lines = lib.filter (line: line != "") (map lib.trim (lib.splitString "\n" table.content));
      in
      {
        # New connections leave only through lo and the listed interfaces, or
        # to the exceptions; replies and neighbor discovery leave through any.
        # Forwarded traffic gets the same rules, without lo.
        testKillSwitchTable = {
          expr = {
            inherit (table) family;
            inherit lines;
          };
          expected = {
            family = "inet";
            lines = [
              "chain output {"
              "type filter hook output priority filter; policy drop;"
              "oifname { \"lo\", \"wg0\" } accept"
              "ct state { established, related } accept"
              "icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept"
              "ip daddr { 192.168.1.0/24 } accept"
              "ip6 daddr { fd00::/8 } accept"
              "}"
              "chain forward {"
              "type filter hook forward priority filter; policy drop;"
              "oifname { \"wg0\" } accept"
              "ct state { established, related } accept"
              "ip daddr { 192.168.1.0/24 } accept"
              "ip6 daddr { fd00::/8 } accept"
              "}"
            ];
          };
        };
      };
  }

  # ksr: a kill switch without requireFirewall.
  {
    module.networking.namespaces.ksr = {
      killSwitch.interfaces = [ "tun0" ];
      requireFirewall = false;
    };

    tests =
      { cfg, ... }:
      {
        # Without requireFirewall, attached services can run while the table
        # isn't loaded, which defeats the kill switch.
        testKillSwitchWithoutRequireFirewallWarns = {
          expr = lib.filter (lib.hasPrefix "networking.namespaces.ksr.killSwitch") cfg.warnings;
          expected = [
            "networking.namespaces.ksr.killSwitch is set, but requireFirewall is off. The services attached to the namespace can then run while the kill switch's table isn't loaded, for example before the namespace's firewall starts or after it fails. Set requireFirewall = true."
          ];
        };
      };
  }

  # Bad host: ksn, a kill switch in a namespace without nftables, and kse,
  # exceptions without a kill switch.
  {
    badModule.networking.namespaces = {
      ksn = {
        killSwitch.interfaces = [ "wg0" ];
        config.networking.nftables.enable = false;
      };
      kse.killSwitch.allowedEgress = [ "192.168.1.0/24" ];
    };

    tests =
      { bad, ... }:
      {
        # Without nftables in the namespace, the table wouldn't load; exceptions
        # without a kill switch would silently do nothing.
        testKillSwitchMistakesAreReported = {
          expr = h.failedWith "networking.namespaces.ks" bad;
          expected = [
            "networking.namespaces.kse.killSwitch.allowedEgress is set, but killSwitch.interfaces is empty, so the kill switch is off and allowedEgress has no effect. Set killSwitch.interfaces, or remove allowedEgress."
            "networking.namespaces.ksn.killSwitch is set, but the namespace doesn't use nftables. The kill switch is an nftables table, so it wouldn't be loaded. Remove `networking.nftables.enable = false` from the namespace's config."
          ];
        };
      };
  }
]
