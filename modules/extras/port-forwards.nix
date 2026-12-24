# networking.namespaces.<name>.portForwards: ports on the host forwarded to a
# service in a namespace with DNAT. It adds:
#   - on the host, DNAT to the namespace's address on a veth: an nftables
#     table, or networking.nat.forwardPorts on a host with the iptables
#     firewall,
#   - an opening for the port on that veth in the namespace's firewall (not on
#     every interface: in a VPN namespace that would expose it on the tunnel),
#   - masquerading on the host (in the same nftables table), so replies come
#     back over the veth instead of taking the namespace's default route.
# Routing replies to the clients instead (masquerade = false) is left to the
# namespace's own config: a route applies to all of the namespace's traffic,
# not to one forward.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  namespaces = import ../netns/lib/namespaces.nix { inherit lib; };
  veths = import ../netns/lib/veths.nix { inherit lib; };
  addressLib = import ./lib/addresses.nix { inherit lib; };

  nat = config.networking.nat;
  nft = config.networking.nftables.enable;
  enabled = namespaces.enabledNamespaces config.networking.namespaces;

  forwardOpts =
    { config, ... }:
    {
      options = {
        proto = mkOption {
          type = types.enum [
            "tcp"
            "udp"
          ];
          default = "tcp";
          description = "The protocol of the forwarded port.";
        };
        port = mkOption {
          type = types.port;
          description = "The port the service listens on inside the namespace.";
        };
        hostPort = mkOption {
          type = types.port;
          default = config.port;
          defaultText = lib.literalExpression "port";
          description = ''
            The port on the host to forward. Traffic to it that comes in on `hostInterface`
            goes to `port` in the namespace.
          '';
        };
        hostInterface = mkOption {
          type = types.nullOr types.str;
          default = nat.externalInterface;
          defaultText = lib.literalExpression "config.networking.nat.externalInterface";
          description = ''
            The host interface to forward `hostPort` from. To forward a port from several
            interfaces, add a forward for each. A value other than the default needs
            `networking.nftables.enable` on the host.
          '';
        };
        hostAddress = mkOption {
          type = types.nullOr addressLib.ipv4Address;
          default = if config.hostInterface == nat.externalInterface then nat.externalIP else null;
          defaultText = lib.literalMD "`networking.nat.externalIP` on `networking.nat.externalInterface`, otherwise `null`";
          description = ''
            The host's IPv4 address to forward `hostPort` from, on `hostInterface`. With
            `null`, IPv4 traffic to any of the host's addresses is forwarded. A value other
            than the default needs `networking.nftables.enable` on the host.
          '';
        };
        hostAddress6 = mkOption {
          type = types.nullOr addressLib.ipv6Address;
          default = if config.hostInterface == nat.externalInterface then nat.externalIPv6 else null;
          defaultText = lib.literalMD "`networking.nat.externalIPv6` on `networking.nat.externalInterface`, otherwise `null`";
          description = ''
            The host's IPv6 address to forward `hostPort` from, on `hostInterface`. With
            `null`, IPv6 traffic to any of the host's addresses is forwarded. A value other
            than the default needs `networking.nftables.enable` on the host.
          '';
        };
        veth = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            The name of the veth pair in `networking.veths` that forwarded traffic comes in
            by. The pair must have one end in this namespace and the other on the host.
            IPv4 traffic is forwarded to the first IPv4 address of this namespace's end, and
            IPv6 traffic to its first IPv6 address, if it has one. With `null`, the forward
            uses the only pair with ends in this namespace and on the host.
          '';
        };
        masquerade = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether the host masquerades this forward's connections, so they come from the
            host's end of the veth. Replies then come back over the veth, whatever the
            namespace's default route is, but the service sees that address in place of
            each client's. This needs `networking.nftables.enable` on the host.

            With `false`, the service sees each client's real address, but replies reach
            only the clients that the namespace routes over the veth, for example with
            `config.ipv4.routes` or `config.ipv6.routes` on the namespace's end. Such a route applies to all of
            the namespace's traffic to those clients' networks, not only this forward's.
          '';
        };
      };
    };

  # Namespace `ns`'s end of veth pair `v`, or null.
  endOf = ns: v: lib.findFirst (e: e.pair == v) null (veths.endsIn config ns.name);

  # The veth pair that forward `f` of namespace `ns` enters by, or null if
  # there's no single candidate (an assertion reports it).
  vethOf =
    ns: f:
    if f.veth != null then
      f.veth
    else
      let
        toHost = map (e: e.pair) (lib.filter (e: e.peer.namespace == null) (veths.endsIn config ns.name));
      in
      if lib.length toHost == 1 then lib.head toHost else null;

  # Whether forward `f` of namespace `ns` enters by a veth to the host.
  vethToHost =
    ns: f:
    let
      v = vethOf ns f;
      e = if v == null then null else endOf ns v;
    in
    e != null && e.peer.namespace == null;

  # Forward `f` of namespace `n`, with everything resolved, and the first
  # reason it can't work, if any. `targets` holds one entry per family the
  # namespace's end has an address in: the family, the end's first address
  # there (the DNAT target), and the forward's host address in that family.
  resolve =
    n: ns: f:
    let
      v = vethOf ns f;
      end = if v == null then null else endOf ns v;
      known = end != null;
      peer = if known then end.peer else null;
      i = if known then ns.eval.config.networking.interfaces.${end.name} or null else null;
      firstAddress = family: if i != null && i.${family}.addresses != [ ] then (lib.head i.${family}.addresses).address else null;
      targetIn = family: hostAddress: {
        inherit family hostAddress;
        addr = firstAddress family;
      };
      targets = lib.filter (t: t.addr != null) [
        (targetIn "ipv4" f.hostAddress)
        (targetIn "ipv6" f.hostAddress6)
      ];
      at = "networking.namespaces.${n}.portForwards (${f.proto} ${toString f.hostPort})";
    in
    {
      inherit
        n
        f
        peer
        targets
        ;
      problem =
        if v == null then
          "${at}: set `veth`. The namespace doesn't have exactly one veth with its other end on the host."
        else if !known then
          "${at}: networking.veths.${v} has no end in this namespace."
        else if !vethToHost ns f then
          "${at}: networking.veths.${v}'s other end is in namespace ${peer.namespace}, not on the host."
        else if targets == [ ] then
          "${at}: ${end.opt} needs an IP address, in its `config` or in networking.namespaces.<n>.config.networking.interfaces.${end.name}. It's the DNAT target."
        else if f.hostInterface == null then
          "${at}: set `hostInterface`, or set networking.nat.externalInterface on the host."
        else if
          !nft
          && (
            f.hostInterface != nat.externalInterface
            || f.hostAddress != nat.externalIP
            || f.hostAddress6 != nat.externalIPv6
          )
        then
          "${at}: a `hostInterface`, `hostAddress` or `hostAddress6` other than networking.nat.externalInterface, networking.nat.externalIP and networking.nat.externalIPv6 needs networking.nftables.enable on the host."
        else if f.masquerade && !nft then
          "${at}: `masquerade` needs networking.nftables.enable on the host. Set it, or set `masquerade = false` and route replies to the clients in the namespace's config."
        else
          null;
    };

  # A resolved forward, as one rule per family it forwards.
  rulesOf = x: map (t: x // t) x.targets;

  forwards = lib.concatLists (lib.mapAttrsToList (n: ns: map (resolve n ns) ns.portForwards) enabled);
  working = lib.filter (x: x.problem == null) forwards;
  # The rules of the forwards that work.
  rules = lib.concatMap rulesOf working;
  masqueraded = lib.filter (r: r.f.masquerade) rules;
  anyIPv6 = lib.any (r: r.family == "ipv6") rules;

  familyName = family: if family == "ipv6" then "IPv6" else "IPv4";
  # The nftables keyword of a family, as in `ip daddr` or `dnat ip6 to`.
  nftFamily = family: if family == "ipv6" then "ip6" else "ip";
  # A rule's DNAT target, as `address:port`, with brackets for IPv6.
  targetOf =
    r: if r.family == "ipv6" then "[${r.addr}]:${toString r.f.port}" else "${r.addr}:${toString r.f.port}";
  # A match on the rule's host address, if it has one. `prefix` is "" before
  # DNAT and "ct original " after.
  hostAddressMatch =
    prefix: r: lib.optionalString (r.hostAddress != null) "${prefix}${nftFamily r.family} daddr ${r.hostAddress} ";

  # Rules with the same host port, interface and family can't all have the
  # port unless each has its own host address.
  hostPortOf = r: "${r.f.proto} ${toString r.f.hostPort} on ${r.f.hostInterface}, ${familyName r.family}";
  # The rules of every forward with a host interface, including those with
  # other problems, so a clash is reported too.
  rulesWithInterface = lib.concatMap rulesOf (lib.filter (x: x.f.hostInterface != null) forwards);

  nsOpts =
    { config, ... }:
    let
      ns = config;
      # Namespace side: only what needs no nested evaluation (the namespace's
      # `config` is its input). Forwards that can't work are skipped here;
      # the host's assertions report them.
      usable = lib.filter (vethToHost ns) ns.portForwards;
      # The interface name of the end a usable forward enters by.
      interfaceOf = f: (endOf ns (vethOf ns f)).name;
      ports =
        interface: proto:
        lib.unique (map (f: f.port) (lib.filter (f: interfaceOf f == interface && f.proto == proto) usable));
    in
    {
      options.portForwards = mkOption {
        default = [ ];
        description = ''
          Ports on the host to forward to services in this namespace. For each forward, the
          host redirects incoming traffic (DNAT) to this namespace's end of a veth: IPv4
          traffic to the end's IPv4 address, and IPv6 traffic to its IPv6 address.
          This namespace's firewall opens the port on that veth. Unless
          `masquerade = false`, the host also masquerades the connections, so replies come
          back over the veth.

          Any forward turns on the host's `networking.nat`. A forward over IPv6 also turns on
          `networking.nat.enableIPv6`, which turns on the host's IPv6 forwarding.
        '';
        example = lib.literalExpression ''
          [ { port = 8080; } ]
        '';
        type = types.listOf (types.submodule forwardOpts);
      };

      config.config = lib.mkIf (usable != [ ]) {
        networking.firewall.interfaces = lib.genAttrs (lib.unique (map interfaceOf usable)) (interface: {
          allowedTCPPorts = ports interface "tcp";
          allowedUDPPorts = ports interface "udp";
        });
      };
    };
in
{
  options.networking.namespaces = mkOption {
    type = types.attrsOf (types.submodule nsOpts);
  };

  config = lib.mkIf (forwards != [ ]) {
    # `nat,forwardPorts` only with
    # iptables: with nftables, NixOS's NAT (nat-nftables.nix) also adds, for
    # every forwardPorts entry, a masquerade rule we can't turn off:
    #
    #   iifname != "<externalInterface>" ip daddr . meta l4proto . th dport
    #     { <destination>, … } masquerade comment "port forward loopback snat"
    #
    # It's for LAN hosts reaching a forward through the host's address, and
    # it assumes the destination is only reached through the forward. A
    # namespace's service is also reached directly, from other namespaces
    # (a reverse proxy in its own namespace, say). Those connections would be
    # masqueraded too, so the service would see the host's end of its veth
    # instead of the client, whatever `masquerade` says. The nftables table
    # below does the DNAT instead. The iptables backend adds such a rule only
    # for `loopbackIPs`, which we don't set.
    networking.nat = {
      enable = true;
      # The host forwards the IPv6 traffic it redirects.
      enableIPv6 = lib.mkIf anyIPv6 true;
      forwardPorts = lib.mkIf (!nft) (
        map (r: {
          inherit (r.f) proto;
          sourcePort = r.f.hostPort;
          destination = targetOf r;
        }) rules
      );
    };

    # DNAT matches the host port coming in by hostInterface, to the host
    # address if it's set. Masquerading matches the same on the connection's
    # original direction, so the rule is this forward's alone (a forward of
    # the same service on another interface may not be masqueraded), and `ct
    # status dnat`, so the host's own connections to the namespace aren't.
    networking.nftables.tables.netns-port-forwards = lib.mkIf (nft && rules != [ ]) {
      family = "inet";
      content = ''
        chain pre {
          type nat hook prerouting priority dstnat; policy accept;
          ${lib.concatMapStringsSep "\n    " (
            r:
            ''iifname "${r.f.hostInterface}" meta nfproto ${r.family} ${hostAddressMatch "" r}${r.f.proto} dport ${toString r.f.hostPort} dnat ${nftFamily r.family} to ${targetOf r} comment "netns ${r.n}"''
          ) rules}
        }
        ${lib.optionalString (masqueraded != [ ]) ''
          chain post {
            type nat hook postrouting priority srcnat; policy accept;
            ${lib.concatMapStringsSep "\n    " (
              r:
              ''iifname "${r.f.hostInterface}" oifname "${r.peer.name}" ${nftFamily r.family} daddr ${r.addr} ${r.f.proto} dport ${toString r.f.port} ct status dnat ${hostAddressMatch "ct original " r}ct original proto-dst ${toString r.f.hostPort} masquerade comment "netns ${r.n}"''
            ) masqueraded}
          }
        ''}
      '';
    };

    assertions =
      map (x: {
        assertion = x.problem == null;
        message = x.problem;
      }) forwards
      ++ map (
        k:
        let
          same = lib.filter (r: hostPortOf r == k) rulesWithInterface;
          first = lib.head same;
          addresses = map (r: r.hostAddress) same;
          addressOption = if first.family == "ipv6" then "hostAddress6" else "hostAddress";
        in
        {
          assertion = lib.length same == 1 || (!lib.elem null addresses && lib.allUnique addresses);
          message = "Host port ${first.f.proto} ${toString first.f.hostPort} on ${first.f.hostInterface} is forwarded more than once over ${familyName first.family}, in the portForwards of namespaces ${
            lib.concatStringsSep ", " (lib.unique (map (r: r.n) same))
          }. Give each a different `${addressOption}`, or use different ports.";
        }
      ) (lib.unique (map hostPortOf rulesWithInterface));
  };
}
