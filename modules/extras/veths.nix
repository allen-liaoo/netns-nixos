# Shorthand on the ends of networking.veths: an end's IPv4 address, routes
# through its peer, and masquerading of what the peer sends through it. Each
# goes where the end is, the host's or its namespace's networking:
#   - `address` and `routes` into the end's networking.interfaces.<name>.ipv4,
#   - `masquerade` into networking.nat.internalInterfaces.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  veths = import ../netns/lib/veths.nix { inherit lib; };

  hostConfig = config;

  ipv4Subnet = types.strMatching "[0-9]{1,3}(\\.[0-9]{1,3}){3}/([0-9]|[12][0-9]|3[0-2])";

  # "192.168.15.1/24" as { address = "192.168.15.1"; prefixLength = 24; }.
  parseSubnet =
    subnet:
    let
      parts = lib.splitString "/" subnet;
    in
    {
      address = lib.elemAt parts 0;
      prefixLength = lib.toInt (lib.elemAt parts 1);
    };

  # An end's `address` and `routes`, as networking.interfaces.<name>. A route
  # goes through the peer's address; without one, an assertion reports it.
  interfaceOf =
    end:
    let
      gateway = if end.peer.address == null then null else (parseSubnet end.peer.address).address;
      routeThroughPeer = subnet: parseSubnet subnet // { via = gateway; };
    in
    {
      ipv4.addresses = lib.optional (end.address != null) (parseSubnet end.address);
      ipv4.routes = lib.optionals (gateway != null) (map routeThroughPeer end.routes);
    };

  # The networking the ends in namespace `nsName` (null: the host) add there.
  networkingOf =
    nsName:
    let
      # The ends there that set any of the options.
      ends = lib.filter (end: end.address != null || end.routes != [ ] || end.masquerade) (
        veths.endsIn hostConfig nsName
      );
      masqueraded = lib.filter (end: end.masquerade) ends;
    in
    {
      networking.interfaces = lib.listToAttrs (map (end: lib.nameValuePair end.name (interfaceOf end)) ends);
      networking.nat = lib.mkIf (masqueraded != [ ]) {
        enable = true;
        internalInterfaces = map (end: end.name) masqueraded;
      };
    };

  endOpts = {
    options = {
      address = mkOption {
        type = types.nullOr ipv4Subnet;
        default = null;
        example = "192.168.15.1/24";
        description = ''
          This end's IPv4 address and prefix length. It's added to this end's
          `config.ipv4.addresses`.
        '';
      };
      routes = mkOption {
        type = types.listOf ipv4Subnet;
        default = [ ];
        example = [ "192.168.1.0/24" ];
        description = ''
          Subnets that this end sends traffic to through the other end. This end gets a
          route to each subnet, with the other end's `address` as the gateway, so the other
          end must set `address`. `"0.0.0.0/0"` sends all traffic through the other end.

          For example, a namespace's end with `routes = [ "192.168.1.0/24" ]` reaches the
          LAN through the host's end, as the diagram in `masquerade` shows. The other end
          passes the traffic on only if IPv4 forwarding is on there, which `masquerade` on
          the other end turns on.
        '';
      };
      masquerade = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Whether to masquerade the other end's traffic that arrives on this end. Such
          traffic leaves this end's namespace through another of its interfaces,
          with that interface's address as its source instead of the other end's.
          Replies then come back through this end, so the networks the
          traffic reaches don't need a route to the veth.

          For example, if a namespace reaches the LAN through the host, then to let the LAN
          see the host's address instead of the namespace's, set `masquerade` on the host's end:

          ```
          [namespace]                      [host]
            ve-ns  --------------------->  ve-ns-host  --forwarded-->  eth0  ---->  LAN
            routes = [ "192.168.1.0/24" ]  masquerade = true           source address
                                                                       becomes eth0's
          ```

          This end's namespace gets `networking.nat`, with this end in
          `networking.nat.internalInterfaces`, which also turns on IPv4 forwarding.
        '';
      };
    };
  };

  # The namespace's side, set in its own `config` (as port-forwards.nix does):
  # writing networking.namespaces from the host's options would declare any
  # namespace an end names.
  nsOpts =
    { name, ... }:
    {
      config.config = networkingOf name;
    };
in
{
  options.networking.veths = mkOption {
    type = types.attrsWith {
      placeholder = "pair";
      elemType = types.attrsWith {
        placeholder = "namespace";
        elemType = types.submodule endOpts;
      };
    };
  };

  options.networking.namespaces = mkOption {
    type = types.attrsOf (types.submodule nsOpts);
  };

  config = lib.mkMerge [
    (networkingOf null)
    {
      assertions = map (end: {
        assertion = end.routes == [ ] || end.peer.address != null;
        message = "${end.opt}.routes is set, but the other end of networking.veths.${end.pair} has no `address`. The routes go through that address, so they aren't added. Set `address` on the other end.";
      }) (veths.ends config);
    }
  ];
}
