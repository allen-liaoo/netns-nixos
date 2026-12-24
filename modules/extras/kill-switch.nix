# networking.namespaces.<name>.killSwitch: new connections leave the
# namespace only through the listed interfaces, as an nftables table in the
# namespace's `config`. Replies leave through any interface. The host adds
# an assertion that the namespace uses nftables, and a warning when its
# services aren't bound to the firewall that loads the table.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  namespaces = import ../netns/lib/namespaces.nix { inherit lib; };

  enabled = namespaces.enabledNamespaces config.networking.namespaces;
  # The enabled namespaces that set killSwitch.interfaces.
  switched = lib.filterAttrs (_: ns: ns.killSwitch.interfaces != [ ]) enabled;

  ipv4Subnet = types.strMatching "[0-9]{1,3}(\\.[0-9]{1,3}){3}(/([0-9]|[12][0-9]|3[0-2]))?";
  ipv6Subnet = types.strMatching "[0-9a-fA-F:]*:[0-9a-fA-F:.]*(/[0-9]{1,3})?";

  isIPv6 = lib.hasInfix ":";
  quote = name: ''"${name}"'';
  # An nftables set of `elements`, as written in a rule.
  nftSet = elements: "{ ${lib.concatStringsSep ", " elements} }";

  # The table for a namespace's kill switch.
  tableOf =
    killSwitch:
    let
      interfaces = map quote killSwitch.interfaces;
      ipv4Egress = lib.filter (subnet: !isIPv6 subnet) killSwitch.allowedEgress;
      ipv6Egress = lib.filter isIPv6 killSwitch.allowedEgress;
      egressRules = lib.concatStrings (
        lib.optional (ipv4Egress != [ ]) "\n  ip daddr ${nftSet ipv4Egress} accept"
        ++ lib.optional (ipv6Egress != [ ]) "\n  ip6 daddr ${nftSet ipv6Egress} accept"
      );
    in
    {
      family = "inet";
      # Neighbor discovery never leaves the link, and without it IPv6 on
      # the other interfaces would stop working.
      content = ''
        chain output {
          type filter hook output priority filter; policy drop;
          oifname ${nftSet ([ (quote "lo") ] ++ interfaces)} accept
          ct state { established, related } accept
          icmpv6 type { nd-neighbor-solicit, nd-neighbor-advert } accept${egressRules}
        }
        chain forward {
          type filter hook forward priority filter; policy drop;
          oifname ${nftSet interfaces} accept
          ct state { established, related } accept${egressRules}
        }
      '';
    };

  nsOpts =
    { config, ... }:
    {
      options.killSwitch = {
        interfaces = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "wg0" ];
          description = ''
            The interfaces that new connections may leave this namespace through, such as a
            VPN tunnel. Setting it turns on the kill switch, which drops every new connection
            that would leave through another interface. The loopback interface is always
            allowed. The kill switch also applies to traffic that this namespace forwards for
            other namespaces or hosts.

            The kill switch doesn't drop replies. For example, a service in this namespace could
            still answer a port forward from the host, because that connection came in over
            the veth to the host.

            The kill switch is an nftables table in this namespace, so the namespace must use
            nftables, which is the default. With `requireFirewall` on, services attached to the
            namespace start only after the table is loaded.
          '';
        };
        allowedEgress = mkOption {
          type = types.listOf (types.either ipv4Subnet ipv6Subnet);
          default = [ ];
          example = [ "192.168.1.0/24" ];
          description = ''
            Addresses and subnets that new connections may reach through any interface, as
            exceptions to the kill switch. For example, with `"192.168.1.0/24"`, a service in a
            VPN namespace can reach a NAS on the LAN over the veth to the host. The kill switch
            only allows these connections, so the namespace still needs a route to each
            address or subnet.
          '';
        };
      };

      config.config = lib.mkIf (config.killSwitch.interfaces != [ ]) {
        networking.nftables.tables.kill-switch = tableOf config.killSwitch;
      };
    };
in
{
  options.networking.namespaces = mkOption {
    type = types.attrsOf (types.submodule nsOpts);
  };

  config = {
    assertions =
      lib.mapAttrsToList (n: ns: {
        assertion = ns.eval.config.networking.nftables.enable;
        message = "networking.namespaces.${n}.killSwitch is set, but the namespace doesn't use nftables. The kill switch is an nftables table, so it wouldn't be loaded. Remove `networking.nftables.enable = false` from the namespace's config.";
      }) switched
      ++ lib.mapAttrsToList (n: ns: {
        assertion = ns.killSwitch.allowedEgress == [ ] || ns.killSwitch.interfaces != [ ];
        message = "networking.namespaces.${n}.killSwitch.allowedEgress is set, but killSwitch.interfaces is empty, so the kill switch is off and allowedEgress has no effect. Set killSwitch.interfaces, or remove allowedEgress.";
      }) enabled;

    warnings = lib.mapAttrsToList (
      n: _:
      "networking.namespaces.${n}.killSwitch is set, but requireFirewall is off. The services attached to the namespace can then run while the kill switch's table isn't loaded, for example before the namespace's firewall starts or after it fails. Set requireFirewall = true."
    ) (lib.filterAttrs (_: ns: !ns.requireFirewall) switched);
  };
}
