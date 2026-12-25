# The options both implementations share: each entry of isolation.namespaces
# is a namespace for one service, with who it may open connections to.
# router.nix and veth-pairs.nix each import this file and build the
# networking behind it. See docs/guides/isolating-services.md.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  cfg = config.isolation;

  namespaceOptions = {
    options = {
      id = mkOption {
        type = types.ints.between 1 254;
        description = "A number unique among the namespaces, which the namespace's addresses are made from.";
      };
      ports = mkOption {
        type = types.listOf types.port;
        default = [ ];
        description = "The TCP ports the namespace's service listens on, open to the namespaces that talk to it.";
      };
      talksTo = mkOption {
        type = types.listOf types.str;
        default = [ ];
        description = "The namespaces this one may open connections to, on their ports.";
      };
      lan = mkOption {
        type = types.bool;
        default = false;
        description = "Whether this namespace may open connections to the LAN, isolation.lanSubnet.";
      };
    };
  };

  # That namespace `name`'s talksTo entry `to` names a namespace
  talksToAssertion = name: to: {
    assertion = cfg.namespaces ? ${to};
    message = "isolation.namespaces.${name}.talksTo: ${to} isn't a namespace in isolation.namespaces.";
  };
  talksToAssertionsOf = name: ns: map (talksToAssertion name) ns.talksTo;
in
{
  options.isolation = {
    lanSubnet = mkOption {
      type = types.str;
      example = "192.168.1.0/24";
      description = "The LAN, which namespaces with `lan = true` may open connections to.";
    };
    namespaces = mkOption {
      type = types.attrsOf (types.submodule namespaceOptions);
      default = { };
      description = "The namespaces, one for each service.";
    };
    addresses = mkOption {
      type = types.attrsOf types.str;
      readOnly = true;
      description = "Each namespace's address, by name, which the implementation sets. Services connect to each other at these addresses.";
    };
  };

  config.assertions = [
    {
      assertion = lib.allUnique (lib.mapAttrsToList (_: ns: ns.id) cfg.namespaces);
      message = "isolation.namespaces: two namespaces have the same id, so they would have the same addresses. Give each namespace its own id.";
    }
  ]
  ++ lib.concatLists (lib.mapAttrsToList talksToAssertionsOf cfg.namespaces);
}
