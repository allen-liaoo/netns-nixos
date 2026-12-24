# Shorthand on the ends of networking.veths: an end's IP addresses, routes
# through its peer, and masquerading of what the peer sends through it. Each
# goes where the end is, the host's or its namespace's networking:
#   - `addresses` and `routes` into the end's networking.interfaces.<name>,
#     ipv4 or ipv6 by the address's family,
#   - `masquerade` into networking.nat.internalInterfaces.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  veths = import ../netns/lib/veths.nix { inherit lib; };

  hostConfig = config;

  ipv4Subnet = types.strMatching "[0-9]{1,3}(\\.[0-9]{1,3}){3}/([0-9]|[12][0-9]|3[0-2])";
  ipv6Subnet = types.strMatching "[0-9a-fA-F:.]*:[0-9a-fA-F:.]*/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8])";
  ipSubnet = types.either ipv4Subnet ipv6Subnet;

  isIPv6 = lib.hasInfix ":";
  # The entries of `subnets` in family `family` ("ipv4" or "ipv6").
  inFamily = family: lib.filter (subnet: isIPv6 subnet == (family == "ipv6"));
  families = [
    "ipv4"
    "ipv6"
  ];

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

  # The peer's first address in `family`, the gateway of this end's routes
  # in that family, or null (an assertion reports routes without one).
  gatewayOf =
    end: family:
    let
      peerAddresses = inFamily family end.peer.addresses;
    in
    if peerAddresses == [ ] then null else (parseSubnet (lib.head peerAddresses)).address;

  # An end's `addresses` and `routes` in `family`, as
  # networking.interfaces.<name>.<family>.
  familyOf =
    end: family:
    let
      gateway = gatewayOf end family;
      routeThroughPeer = subnet: parseSubnet subnet // { via = gateway; };
    in
    {
      addresses = map parseSubnet (inFamily family end.addresses);
      routes = lib.optionals (gateway != null) (map routeThroughPeer (inFamily family end.routes));
    };

  # An end's `addresses` and `routes`, as networking.interfaces.<name>.
  interfaceOf = end: lib.genAttrs families (familyOf end);

  # The networking the ends in namespace `nsName` (null: the host) add there.
  networkingOf =
    nsName:
    let
      # The ends there that set any of the options.
      ends = lib.filter (end: end.addresses != [ ] || end.routes != [ ] || end.masquerade) (
        veths.endsIn hostConfig nsName
      );
      masqueraded = lib.filter (end: end.masquerade) ends;
      # IPv6 traffic arrives from a peer with an IPv6 address.
      masqueradesIPv6 = lib.any (end: inFamily "ipv6" end.peer.addresses != [ ]) masqueraded;
    in
    {
      networking.interfaces = lib.listToAttrs (map (end: lib.nameValuePair end.name (interfaceOf end)) ends);
      networking.nat = lib.mkIf (masqueraded != [ ]) {
        enable = true;
        enableIPv6 = lib.mkIf masqueradesIPv6 true;
        internalInterfaces = map (end: end.name) masqueraded;
      };
    };

  endOpts = {
    options = {
      addresses = mkOption {
        type = types.listOf ipSubnet;
        default = [ ];
        example = [
          "192.168.15.1/24"
          "fd00:15::1/64"
        ];
        description = ''
          This end's IPv4 and IPv6 addresses, each with its prefix length. They're added to
          this end's `config.ipv4.addresses` and `config.ipv6.addresses`.
        '';
      };
      routes = mkOption {
        type = types.listOf ipSubnet;
        default = [ ];
        example = [ "192.168.1.0/24" ];
        description = ''
          Subnets that this end sends traffic to through the other end. This end gets a
          route to each subnet, with the other end's first address of the same family as the
          gateway, so the other end must have an address of that family in `addresses`.
          `"0.0.0.0/0"` and `"::/0"` send all IPv4 and all IPv6 traffic through the other end.

          For example, a namespace's end with `routes = [ "192.168.1.0/24" ]` reaches the
          LAN through the host's end, as the diagram in `masquerade` shows. The other end
          passes the traffic on only if forwarding is on there, which `masquerade` on the
          other end turns on.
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
          `networking.nat.internalInterfaces`, which also turns on IPv4 forwarding. If the
          other end has an IPv6 address, the namespace also gets
          `networking.nat.enableIPv6`, which masquerades IPv6 traffic too and turns on IPv6
          forwarding.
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

  # Routes in `family` through an end's peer, which has no address in that
  # family to be their gateway.
  routesWithoutGateway =
    end: family: inFamily family end.routes != [ ] && gatewayOf end family == null;
  familyName = family: if family == "ipv6" then "IPv6" else "IPv4";
  routeAssertion = end: family: {
    assertion = !routesWithoutGateway end family;
    message = "${end.opt}.routes has ${familyName family} subnets, but the other end of networking.veths.${end.pair} has no ${familyName family} address in `addresses`. The ${familyName family} routes go through that address, so they aren't added. Add an ${familyName family} address to the other end's `addresses`.";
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
      assertions = lib.concatMap (end: map (routeAssertion end) families) (veths.ends config);
    }
  ];
}
