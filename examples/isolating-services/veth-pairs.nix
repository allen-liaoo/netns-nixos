# isolation.namespaces, implemented with a veth pair for each talksTo entry:
# if a talks to b, a's ve-b is linked to b's ve-a, and b opens its ports on
# ve-a. A namespace that may reach the LAN also gets a veth to the host,
# which masquerades its traffic.
#
#   [a] ve-b ── ve-a [b] ve-c ── ve-b [c]
#   [a] ve-c ── ve-a [c]
#   [a] ve-host ── ve-a (host) ── LAN
#
# Needs nixosModules.netns-extras.
{ config, lib, ... }:
let
  cfg = config.isolation;

  # A namespace's address, the same on each of its veths to other namespaces
  addressOf = name: "10.200.0.${toString cfg.namespaces.${name}.id}";

  # The end in namespace `self` of the veth to namespace `peer`: the
  # namespace's address, and a route to the peer's address
  end = self: peer: {
    interface = "ve-${peer}";
    config.ipv4 = {
      addresses = [ { address = addressOf self; prefixLength = 32; } ];
      routes = [ { address = addressOf peer; prefixLength = 32; } ];
    };
  };

  # The veth pair for `from` talking to `to`
  talkVeth = from: to: {
    name = "${from}-${to}";
    value = {
      ${from} = end from to;
      ${to} = end to from;
    };
  };
  talkVethsOf = from: ns: map (talkVeth from) ns.talksTo;

  # The veth pair between the host and a namespace that may reach the LAN,
  # on 10.200.<id>.0/30
  lanVeth = name: ns: {
    _host = {
      interface = "ve-${name}";
      addresses = [ "10.200.${toString ns.id}.1/30" ];
      # The LAN sees the host's address, so it needs no route to the namespace.
      masquerade = true;
    };
    ${name} = {
      interface = "ve-host";
      addresses = [ "10.200.${toString ns.id}.2/30" ];
      routes = [ cfg.lanSubnet ];
    };
  };

  # The namespaces that talk to namespace `name`
  talkersTo = name: lib.attrNames (lib.filterAttrs (_: ns: lib.elem name ns.talksTo) cfg.namespaces);

  # A namespace: its ports open on its veths from the namespaces that talk to
  # it. Like every namespace, it doesn't forward unless its configuration
  # says so, so it can't pass one neighbour's traffic on to another.
  serviceNamespace = name: ns: {
    config.networking.firewall.interfaces = lib.genAttrs (map (talker: "ve-${talker}") (talkersTo name)) (
      _: { allowedTCPPorts = ns.ports; }
    );
  };

  # That namespace `name` doesn't talk to a namespace that talks back
  oneWayAssertion = name: to: {
    assertion = !lib.elem name (cfg.namespaces.${to}.talksTo or [ ]);
    message = "isolation.namespaces.${name}.talksTo: ${name} and ${to} talk to each other, but this example links them with a veth pair for each direction, and the two pairs would have the same interface names. Run them in one namespace, or use router.nix.";
  };
  oneWayAssertionsOf = name: ns: map (oneWayAssertion name) ns.talksTo;
in
{
  imports = [ ./options.nix ];

  assertions = lib.concatLists (lib.mapAttrsToList oneWayAssertionsOf cfg.namespaces);

  isolation.addresses = lib.mapAttrs (name: _: addressOf name) cfg.namespaces;

  networking.veths =
    lib.listToAttrs (lib.concatLists (lib.mapAttrsToList talkVethsOf cfg.namespaces))
    // lib.mapAttrs' (name: ns: lib.nameValuePair "${name}-host" (lanVeth name ns)) (
      lib.filterAttrs (_: ns: ns.lan) cfg.namespaces
    );

  networking.namespaces = lib.mapAttrs serviceNamespace cfg.namespaces;
}
