# The networking.namespaces.<name> options, including the internal ones the
# other modules read: the nested evaluation and what's harvested from it.
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:
let
  inherit (lib) mkOption types;
  units = import ./lib/units.nix { inherit lib; };
  harvest = import ./lib/harvest.nix { inherit lib; };
  nested = import ./lib/nested.nix { inherit lib; };
  unsupported = import ./lib/unsupported.nix { inherit lib; };

  hostConfig = config;
  evalNs = nested.evalNs { inherit hostConfig pkgs modulesPath; };

  nsOpts =
    { name, config, ... }:
    {
      options = {
        enable = mkOption {
          type = types.bool;
          default = true;
        };
        name = mkOption {
          type = types.strMatching "[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}";
          default = name;
          readOnly = true;
        };
        config = mkOption {
          type = types.deferredModule;
          default = { };
          description = ''
            NixOS networking configuration of this namespace: `networking.interfaces`,
            `networking.firewall`, `networking.nftables`, `networking.nat`,
            `networking.wireguard`, `networking.nameservers`, `networking.localCommands`, ...
            exactly as for the host.
          '';
          example = lib.literalExpression ''
            {
              networking.interfaces.ve-vpn.ipv4.addresses = [ { address = "10.250.0.2"; prefixLength = 30; } ];
              networking.firewall.allowedTCPPorts = [ 8080 ];
            }
          '';
        };
        eval = mkOption {
          type = types.raw;
          internal = true;
          default = evalNs name [ config.config ];
          description = ''
            The nested evaluation: an attribute set with at least `config` and `options`.
            Overridden by the upstream-test harness, which supplies an existing evaluation.
          '';
        };
        unitMap = mkOption {
          type = types.attrsOf types.str;
          readOnly = true;
          internal = true;
          default =
            lib.mapAttrs' (u: _: lib.nameValuePair u "netns-${name}-${u}") config.harvested
            // removeAttrs (lib.genAttrs (
              lib.attrNames (units.specialTargets name) ++ map (u: "${u}.target") (lib.attrNames config.harvestedTargets)
            ) (units.mapUnit name config)) [ "multi-user.target" ];
          description = ''
            Unit names in the nested evaluation (services without `.service`, targets with
            `.target`) -> unit names on the host. The same renaming harvested units'
            dependencies get, except `multi-user.target`, which stays root's.
          '';
        };
        unsupported = mkOption {
          type = types.listOf types.str;
          readOnly = true;
          internal = true;
          # Each reason starts with the namespace's config, which the option
          # paths in it are relative to, as in the warnings it becomes.
          default = map (r: "networking.namespaces.${name}.config: ${r}") (unsupported.unsupportedOf hostConfig name config);
          description = "Reasons this namespace's configuration can't work in a namespace. Emitted as warnings.";
        };
        harvested = mkOption {
          type = types.raw;
          readOnly = true;
          internal = true;
          default = harvest.harvestedOf config;
          description = "The nested evaluation's services that are redefined on the host.";
        };
        harvestedTargets = mkOption {
          type = types.raw;
          readOnly = true;
          internal = true;
          default = harvest.harvestedTargetsOf config;
          description = "The nested evaluation's targets that are redefined on the host.";
        };
        extraHarvest = mkOption {
          type = types.listOf types.str;
          internal = true;
          default = [ ];
          description = ''
            Regexes of extra service names (without `.service`) in the nested evaluation's
            systemd.services to redefine on the host, for networking services defined outside
            the upstream modules this module knows about. Services from those modules are
            always harvested.
          '';
        };
        requireFirewall = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether services and sockets attached to this namespace (`networkNamespace`)
            are bound to its firewall: they don't start without it, and stop when it stops or
            fails. `false`: they only pull it in, and keep running without it, like services
            on the host.
          '';
        };
        sysctl = mkOption {
          type = types.attrsOf (types.nullOr (types.oneOf [ types.bool types.str types.int ]));
          default = { };
          description = "Extra net.* sysctls; merged over the nested evaluation's net.* boot.kernel.sysctl.";
        };
        nameservers = mkOption {
          type = types.listOf types.str;
          readOnly = true;
          default = config.eval.config.networking.nameservers;
        };
        interfaces = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "eth1" ];
          description = ''
            Existing root-namespace interfaces, such as physical NICs, to move into this
            namespace. Configure them in `config.networking.interfaces`. They return to the
            root namespace when the namespace is stopped.
          '';
        };
        veths = mkOption {
          default = { };
          description = "veth pairs with one end in this namespace. Configure addresses in `config.networking.interfaces`.";
          type = types.attrsOf (
            types.submodule {
              options.peer = {
                name = mkOption { type = types.str; };
                namespace = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                };
              };
            }
          );
        };
      };
    };
in
{
  options.networking.namespaces = mkOption {
    type = types.attrsOf (types.submodule nsOpts);
    default = { };
  };
}
