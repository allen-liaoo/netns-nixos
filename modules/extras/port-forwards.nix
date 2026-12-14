# networking.namespaces.<name>.portForwards: ports on the host forwarded to a
# service in a namespace with DNAT. Shorthand for upstream options only:
#   - host networking.nat.forwardPorts, to the namespace's address on a veth,
#   - an opening for the port on that veth in the namespace's firewall (not on
#     every interface: in a VPN namespace that would expose it on the tunnel),
#   - masquerading on the host (an nftables table), so replies come back over
#     the veth instead of taking the namespace's default route.
# Routing replies to the clients instead (masquerade = false) is left to the
# namespace's own config: a route applies to all of the namespace's traffic,
# not to one forward.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  units = import ../netns/lib/units.nix { inherit lib; };

  hostConfig = config;
  enabled = units.enabledNamespaces config.networking.namespaces;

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
          description = "Protocol of the forwarded port.";
        };
        port = mkOption {
          type = types.port;
          description = "Port the service listens on inside the namespace.";
        };
        hostPort = mkOption {
          type = types.port;
          default = config.port;
          defaultText = lib.literalExpression "port";
          description = "Port on the host's `networking.nat.externalInterface`.";
        };
        veth = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            The veth in this namespace that forwarded traffic enters by. Its first IPv4
            address in `config.networking.interfaces` is the DNAT target. `null`: the
            only veth in `veths` whose peer is on the host.
          '';
        };
        masquerade = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether the host masquerades this forward's connections to its end of the veth,
            so replies come back over the veth whatever the namespace's default route is.
            The service then sees that address as every client's. Needs
            `networking.nftables.enable` on the host.

            `false`: the service sees real client addresses, but replies only reach clients
            the namespace routes over the veth, for example with
            `config.networking.interfaces.<veth>.ipv4.routes`. Such a route applies to all of
            the namespace's traffic to those networks, not only this forward's.
          '';
        };
      };
    };

  # The veth that forward `f` of namespace `ns` enters by, or null if there's
  # no single candidate (an assertion reports it).
  vethOf =
    ns: f:
    if f.veth != null then
      f.veth
    else
      let
        toHost = lib.attrNames (lib.filterAttrs (_: v: v.peer.namespace == null) ns.veths);
      in
      if lib.length toHost == 1 then lib.head toHost else null;

  # Whether forward `f` of namespace `ns` enters by a veth to the host.
  vethToHost =
    ns: f:
    let
      v = vethOf ns f;
    in
    v != null && ns.veths ? ${v} && ns.veths.${v}.peer.namespace == null;

  # Forward `f` of namespace `n`, with everything resolved, and the first
  # reason it can't work, if any.
  resolve =
    n: ns: f:
    let
      v = vethOf ns f;
      known = v != null && ns.veths ? ${v};
      peer = if known then ns.veths.${v}.peer else null;
      i = if known then ns.eval.config.networking.interfaces.${v} or null else null;
      addr = if i != null && i.ipv4.addresses != [ ] then (lib.head i.ipv4.addresses).address else null;
      at = "networking.namespaces.${n}.portForwards (${f.proto} ${toString f.hostPort})";
    in
    {
      inherit
        n
        f
        peer
        addr
        ;
      problem =
        if v == null then
          "${at}: set `veth`. The namespace doesn't have exactly one veth with its peer on the host."
        else if !known then
          "${at}: ${v} isn't in networking.namespaces.<n>.veths."
        else if !vethToHost ns f then
          "${at}: ${v}'s peer is in namespace ${peer.namespace}, not on the host."
        else if addr == null then
          "${at}: ${v} needs an IPv4 address in networking.namespaces.<n>.config.networking.interfaces.${v}, the DNAT target."
        else if f.masquerade && !hostConfig.networking.nftables.enable then
          "${at}: `masquerade` needs networking.nftables.enable on the host. Set it, or set `masquerade = false` and route replies to the clients in the namespace's config."
        else
          null;
    };

  forwards = lib.concatLists (lib.mapAttrsToList (n: ns: map (resolve n ns) ns.portForwards) enabled);
  working = lib.filter (x: x.problem == null) forwards;
  masqueraded = lib.filter (x: x.f.masquerade) working;
  hostPortOf = x: "${x.f.proto} ${toString x.f.hostPort}";

  nsOpts =
    { config, ... }:
    let
      ns = config;
      # Namespace side: only what needs no nested evaluation (the namespace's
      # `config` is its input). Forwards that can't work are skipped here;
      # the host's assertions report them.
      usable = lib.filter (vethToHost ns) ns.portForwards;
      ports =
        v: proto:
        lib.unique (map (f: f.port) (lib.filter (f: vethOf ns f == v && f.proto == proto) usable));
    in
    {
      options.portForwards = mkOption {
        default = [ ];
        description = ''
          Ports on the host forwarded to a service in this namespace (IPv4). Shorthand for
          a host `networking.nat.forwardPorts` entry to this namespace's veth address, an
          opening for the port on that veth in this namespace's firewall, and, unless
          `masquerade = false`, masquerading so replies come back over the veth. Turns on
          the host's `networking.nat`, which needs `networking.nat.externalInterface`.
        '';
        example = lib.literalExpression ''
          [ { port = 8080; } ]
        '';
        type = types.listOf (types.submodule forwardOpts);
      };

      config.config = lib.mkIf (usable != [ ]) {
        networking.firewall.interfaces = lib.genAttrs (lib.unique (map (vethOf ns) usable)) (v: {
          allowedTCPPorts = ports v "tcp";
          allowedUDPPorts = ports v "udp";
        });
      };
    };
in
{
  options.networking.namespaces = mkOption {
    type = types.attrsOf (types.submodule nsOpts);
  };

  config = lib.mkIf (forwards != [ ]) {
    networking.nat = {
      enable = true;
      forwardPorts = map (x: {
        inherit (x.f) proto;
        sourcePort = x.f.hostPort;
        destination = "${x.addr}:${toString x.f.port}";
      }) working;
    };

    # Matched on the connection's original host port, so the rule is this
    # forward's alone, and on `ct status dnat`, so the host's own connections
    # to the namespace aren't masqueraded.
    networking.nftables.tables.netns-port-forwards = lib.mkIf (masqueraded != [ ]) {
      family = "ip";
      content = ''
        chain post {
          type nat hook postrouting priority srcnat; policy accept;
          ${lib.concatMapStringsSep "\n    " (
            x:
            ''oifname "${x.peer.name}" ip daddr ${x.addr} ${x.f.proto} dport ${toString x.f.port} ct status dnat ct original proto-dst ${toString x.f.hostPort} masquerade comment "netns ${x.n}"''
          ) masqueraded}
        }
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
          same = lib.filter (x: hostPortOf x == k) forwards;
        in
        {
          assertion = lib.length same == 1;
          message = "Host port ${k} is forwarded more than once, in the portForwards of namespaces ${
            lib.concatStringsSep ", " (lib.unique (map (x: x.n) same))
          }.";
        }
      ) (lib.unique (map hostPortOf forwards));
  };
}
