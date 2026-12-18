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
          description = "Whether to create this namespace.";
        };
        name = mkOption {
          type = types.strMatching "[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}";
          default = name;
          defaultText = lib.literalExpression "<name>";
          readOnly = true;
          description = ''
            The namespace's name: its path is `/run/netns/<name>`, and its units are named
            `netns@<name>` and `netns-<name>-*`. Taken from the attribute name.
          '';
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
            Whether services, sockets and containers attached to this namespace are bound to
            its firewall: the unit that loads its rules. That's whichever harvested unit NixOS
            orders before `network-pre.target`, so `nftables` or, with iptables, `firewall`.

            With `true`, an attached unit has both `BindsTo=` and `After=` on the firewall. It
            starts only once the firewall is active, doesn't start if the firewall fails to
            start (for example, on an error in the ruleset), and stops whenever the firewall
            stops. Reloads don't propagate, so `nixos-rebuild switch` reloads changed rules
            without restarting attached services.

            With `false`, attached units only pull the firewall in, like services on the host,
            and that fails open. If the firewall fails to start, they start anyway, in a
            namespace with no rules. If it stops, its stop command deletes the rules, and they
            keep running without them.

            It follows the firewall's unit, not its rules or a tunnel, so it isn't a VPN kill
            switch:

            - A failed iptables reload removes the old rules and leaves the unit active, with
              no rules. nftables loads a ruleset atomically and keeps the old one when a reload
              fails.
            - Rules changed by hand (`ip netns exec <name> nft flush ruleset`) go unnoticed.
            - A tunnel going down doesn't stop anything. Traffic then takes whatever routes
              are left, such as a veth to the host. To keep it off them, add a rule in `config`
              that only lets traffic out through the tunnel.
          '';
        };
        sysctl = mkOption {
          type = types.attrsOf (types.nullOr (types.oneOf [ types.bool types.str types.int ]));
          default = { };
          example = {
            "net.ipv4.ip_unprivileged_port_start" = 0;
          };
          description = ''
            Extra `net.*` sysctls applied inside this namespace. They take precedence over the
            `net.*` entries of `config.boot.kernel.sysctl`. Other keys aren't per namespace and
            are ignored.
          '';
        };
        nameservers = mkOption {
          type = types.listOf types.str;
          readOnly = true;
          default = config.eval.config.networking.nameservers;
          defaultText = lib.literalExpression "config.networking.nameservers";
          description = ''
            The namespace's nameservers, taken from `config.networking.nameservers`. Services
            attached to the namespace resolve with them.

            When it's empty, attached services keep the host's `/etc/resolv.conf`, and send
            the host's nameservers their queries from inside the namespace. That fails when
            those nameservers are only reachable from the host, such as `127.0.0.53` on a
            host with systemd-resolved. Set `networking.nameservers` in `config` for any
            namespace whose services look names up.
          '';
        };
        interfaces = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "eth1" ];
          description = ''
            Existing host interfaces, such as physical NICs, to move into this
            namespace. Configure them in `config.networking.interfaces`. They return to the
            host when the namespace is stopped.
          '';
        };
        veths = mkOption {
          default = { };
          description = ''
            veth pairs with one end in this namespace, named by the attribute name. Configure
            this end's addresses in `config.networking.interfaces`, and the peer's where it
            lives.
          '';
          example = lib.literalExpression ''
            { ve-vpn.peer.name = "ve-vpn-host"; }
          '';
          type = types.attrsOf (
            types.submodule {
              options.peer = {
                name = mkOption {
                  type = types.str;
                  description = "Name of the veth's other end.";
                };
                namespace = mkOption {
                  type = types.nullOr types.str;
                  default = null;
                  description = ''
                    Namespace of the veth's other end, declared in `networking.namespaces`.
                    `null`: the host.
                  '';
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
    description = ''
      Network namespaces, each with its own interfaces, firewall and routing, configured
      with NixOS's own networking options in `config`. Attach services to one with
      `systemd.services.<name>.networkNamespace`.

      To keep the DNS lookups of attached services inside a namespace, so they don't leak
      to the host's DNS:

      - set `networking.nameservers` in the namespace's `config`;
      - keep NixOS's default name service cache, nsncd, on the host
        (`services.nscd.enableNsncd`, on by default).

      A few lookups still reach the host's resolvers, no matter the configuration: see
      `systemd.services.<name>.networkNamespace`.
    '';
  };
}
