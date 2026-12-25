# isolation.namespaces, implemented with a router namespace: each service's
# namespace has one veth, to a namespace named `router`, and the router's
# firewall decides which connections it forwards. The router reaches the LAN
# through a veth to the host, which masquerades its traffic.
#
#   [a] ve-router ── ve-a [router] ve-host ── ve-router (host) ── LAN
#   [b] ve-router ── ve-b
#
# Needs nixosModules.netns-extras.
{ config, lib, ... }:
let
  cfg = config.isolation;

  # Each service's veth to the router is 10.200.<id>.0/30: the router's end
  # is .1, the service's .2. The router's veth to the host is 10.200.0.0/30.
  serviceAddress = ns: "10.200.${toString ns.id}.2";
  routerAddress = ns: "10.200.${toString ns.id}.1";

  # The veth pair between a service's namespace and the router
  serviceVeth = name: ns: {
    ${name} = {
      interface = "ve-router";
      addresses = [ "${serviceAddress ns}/30" ];
      # Everything goes to the router, which decides what goes further.
      routes = [ "0.0.0.0/0" ];
    };
    # Named ve-<name>, the default
    router.addresses = [ "${routerAddress ns}/30" ];
  };

  # A service's namespace: its ports open on its veth to the router
  serviceNamespace = _: ns: {
    config.networking.firewall.interfaces.ve-router.allowedTCPPorts = ns.ports;
  };

  # The router's rules for one namespace's new connections: to the ports of
  # each namespace it talks to, and to the LAN if it may.
  talkRule = from: to: ''
    iifname "ve-${from}" oifname "ve-${to}" tcp dport { ${lib.concatMapStringsSep ", " toString cfg.namespaces.${to}.ports} } accept
  '';
  lanRule = from: ''
    iifname "ve-${from}" oifname "ve-host" ip daddr ${cfg.lanSubnet} accept
  '';
  rulesOf =
    name: ns: lib.concatMapStrings (talkRule name) ns.talksTo + lib.optionalString ns.lan (lanRule name);
in
{
  imports = [ ./options.nix ];

  assertions = [
    {
      assertion = !(cfg.namespaces ? router);
      message = "isolation.namespaces.router: the name router is taken by the router's own namespace. Give the namespace another name.";
    }
  ];

  isolation.addresses = lib.mapAttrs (_: serviceAddress) cfg.namespaces;

  networking.veths = lib.mapAttrs serviceVeth cfg.namespaces // {
    # The veth pair between the router and the host
    router = {
      _host = {
        interface = "ve-router";
        addresses = [ "10.200.0.1/30" ];
        # Replies to the services go back through the router.
        routes = [ "10.200.0.0/16" ];
        # The LAN sees the host's address, so it needs no route to the services.
        masquerade = true;
      };
      router = {
        interface = "ve-host";
        addresses = [ "10.200.0.2/30" ];
        routes = [ cfg.lanSubnet ];
      };
    };
  };

  networking.namespaces = lib.mapAttrs serviceNamespace cfg.namespaces // {
    router = {
      # `default` too, as networking.nat does: an interface created after
      # the sysctls are applied takes default's value, not all's.
      sysctl."net.ipv4.conf.all.forwarding" = true;
      sysctl."net.ipv4.conf.default.forwarding" = true;
      # With filterForward, the router forwards replies, and only the new
      # connections that extraForwardRules accepts.
      config.networking.firewall = {
        filterForward = true;
        extraForwardRules = lib.concatStrings (lib.mapAttrsToList rulesOf cfg.namespaces);
      };
    };
  };
}
