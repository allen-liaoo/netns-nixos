# The networking.namespaces.<name> options, including the internal ones the
# other modules read (the nested evaluation and what's harvested from it),
# and networking.veths.
{
  config,
  lib,
  pkgs,
  modulesPath,
  ...
}:
let
  inherit (lib) mkOption types;
  namespaces = import ./lib/namespaces.nix { inherit lib; };
  harvest = import ./lib/harvest.nix { inherit lib; };
  nested = import ./lib/nested.nix { inherit lib; };
  unsupported = import ./lib/unsupported.nix { inherit lib; };
  sysctlKeys = import ./lib/sysctl.nix { inherit lib; };
  veths = import ./lib/veths.nix { inherit lib; };
  unitsLib = import ./lib/unit { inherit lib; };

  hostConfig = config;

  vethEndOpts =
    { name, ... }:
    {
      options = {
        namespace = mkOption {
          type = types.nullOr types.str;
          default = null;
          description = ''
            The namespace this end is in, which must be declared in `networking.namespaces`.
            With `null`, the end is on the host.
          '';
        };
        name = mkOption {
          type = types.str;
          default = name;
          defaultText = lib.literalExpression "<end>";
          description = "The interface name of this end. It defaults to the end's attribute name, `<end>`.";
        };
        interface = mkOption {
          type = types.nullOr types.deferredModule;
          default = null;
          description = ''
            Settings for this end's interface, the same as in `networking.interfaces.<name>`.
            They go into the `networking.interfaces` of wherever the end is: the host's, or
            the `config` of the end's namespace.
          '';
        };
      };
    };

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
            The namespace's name, taken from its attribute name. The namespace is mounted at
            `/run/netns/<name>`, and its systemd units are named `netns@<name>` and
            `netns-<name>-*`.
          '';
        };
        config = mkOption {
          type = types.deferredModule;
          default = { };
          description = ''
            The namespace's networking, written with the same options as the host's:
            `networking.interfaces`, `networking.firewall`, `networking.nftables`,
            `networking.nat`, `networking.wireguard`, `networking.nameservers`,
            `networking.localCommands` and so on. It's evaluated as a NixOS configuration of
            its own, but only its networking runs in the namespace.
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
          default = evalNs name ([ config.config ] ++ veths.interfaceModules hostConfig name);
          description = ''
            The nested evaluation of `config`, an attribute set with at least `config` and
            `options`. The upstream-test harness overrides it with an existing evaluation.
          '';
        };
        unitMap = mkOption {
          type = types.attrsOf types.str;
          readOnly = true;
          internal = true;
          default =
            let
              units = unitsLib {
                inherit hostConfig;
                nsName = name;
              };
            in
            lib.mapAttrs' (
              u: _: lib.nameValuePair u (lib.removeSuffix ".service" (units.mapUnitName "${u}.service"))
            ) config.harvested
            // removeAttrs (lib.genAttrs (
              lib.attrNames (namespaces.specialTargets name) ++ map (u: "${u}.target") (lib.attrNames config.harvestedTargets)
            ) units.mapUnitName) [ "multi-user.target" ];
          description = ''
            Maps each harvested unit and special target in the nested evaluation to its name
            on the host, renamed the same way as harvested units' dependencies. Services are
            named without `.service`, targets with `.target`. `multi-user.target` is left out,
            because it keeps naming root's.
          '';
        };
        unsupported = mkOption {
          type = types.listOf types.str;
          readOnly = true;
          internal = true;
          # Each reason starts with the namespace's config, which the option
          # paths in it are relative to, as in the warnings it becomes.
          default = map (r: "networking.namespaces.${name}.config: ${r}") (unsupported.unsupportedOf hostConfig name config);
          description = "Messages saying which parts of `config` can't work in a namespace, and why. Each becomes a warning.";
        };
        harvested = mkOption {
          type = types.raw;
          readOnly = true;
          internal = true;
          default = harvest.harvestedOf config;
          description = "The services of the nested evaluation that are redefined on the host.";
        };
        harvestedTargets = mkOption {
          type = types.raw;
          readOnly = true;
          internal = true;
          default = harvest.harvestedTargetsOf config;
          description = "The targets of the nested evaluation that are redefined on the host.";
        };
        extraHarvest = mkOption {
          type = types.listOf types.str;
          internal = true;
          default = [ ];
          description = ''
            Regexes for more services of the nested evaluation to redefine on the host,
            matched against names without `.service`. They're for networking services from
            modules outside `harvestFiles`. Services from modules in `harvestFiles` are always
            harvested.
          '';
        };
        requireFirewall = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Whether the services, sockets and containers attached to this namespace depend
            on its firewall, the unit that loads the namespace's rules (`nftables`, or
            `firewall` with iptables).

            With `true`, an attached unit starts only after the firewall has started, and
            stops when the firewall stops. If the firewall fails to start, for example
            because of an error in the ruleset, the attached unit doesn't start either. A
            reload doesn't restart attached units, so `nixos-rebuild switch` can change the
            rules without restarting them.

            With `false`, an attached unit only pulls the firewall in, as a service on the
            host does. If the firewall fails to start, the unit starts anyway, in a
            namespace with no rules. If the firewall stops, its rules are deleted, and the
            unit keeps running without them.

            This option isn't a VPN kill switch, because it follows the firewall's unit,
            not the rules or a tunnel:

            - A failed iptables reload removes the old rules but leaves the unit active.
              (A failed nftables reload keeps the old rules.)
            - Rules changed by hand, for example with
              `ip netns exec <name> nft flush ruleset`, go unnoticed.
            - A tunnel going down doesn't stop anything, and traffic then takes the routes
              that are left, such as a veth to the host. To block that, add a rule in
              `config` that lets traffic out only through the tunnel.
          '';
        };
        sysctl = mkOption {
          type = types.attrsOf (types.nullOr (types.oneOf [ types.bool types.str types.int ]));
          default = { };
          example = {
            "net.ipv4.ip_unprivileged_port_start" = 0;
          };
          description = ''
            Extra `net.*` sysctls to set inside this namespace, on top of the `net.*` entries
            of `config.boot.kernel.sysctl`. Where both set a key, this option wins, and
            `null` leaves the key unset. Only `net.*` sysctls are per namespace, so other
            keys fail an assertion. Other keys in `config.boot.kernel.sysctl` are ignored.
          '';
        };
        appliedSysctl = mkOption {
          type = types.raw;
          readOnly = true;
          internal = true;
          default = sysctlKeys.appliedOf config;
          description = "The sysctls applied inside the namespace: the `net.*` keys of `config.boot.kernel.sysctl` and `sysctl`, without keys set to null.";
        };
        nameservers = mkOption {
          type = types.listOf types.str;
          readOnly = true;
          default = config.eval.config.networking.nameservers;
          defaultText = lib.literalExpression "config.networking.nameservers";
          description = ''
            The namespace's nameservers, taken from `config.networking.nameservers`. Services
            attached to the namespace look names up with them.

            When the list is empty, attached services keep the host's `/etc/resolv.conf`, and
            send their queries to the host's nameservers from inside the namespace. That
            fails for nameservers that only the host can reach, such as `127.0.0.53` on a
            host with systemd-resolved. So set `networking.nameservers` in `config` for any
            namespace whose services look names up.
          '';
        };
        interfaces = mkOption {
          type = types.listOf types.str;
          default = [ ];
          example = [ "eth1" ];
          description = ''
            Host interfaces, such as physical NICs, to move into this namespace. Configure
            them in `config.networking.interfaces`. They move back to the host when the
            namespace stops.
          '';
        };
      };
    };
in
{
  options.networking.namespaces = mkOption {
    type = types.attrsOf (types.submodule nsOpts);
    default = { };
    description = ''
      Network namespaces, each with its own interfaces, firewall and routes. A
      namespace's networking is set in its `config`, with NixOS's usual networking
      options. `networking.veths` links a namespace to the host or to another namespace,
      and `systemd.services.<name>.networkNamespace` runs a service inside one.

      To keep the DNS lookups of attached services inside the namespace, so they don't
      go to the host's DNS:

      - set `networking.nameservers` in the namespace's `config`;
      - keep NixOS's default name service cache, nsncd, on the host
        (`services.nscd.enableNsncd`, on by default).

      A few kinds of lookup still go to the host's DNS whatever the configuration, as
      `systemd.services.<name>.networkNamespace` describes.
    '';
  };

  options.networking.veths = mkOption {
    type = types.attrsWith {
      placeholder = "pair";
      elemType = types.attrsWith {
        placeholder = "end";
        elemType = types.submodule vethEndOpts;
      };
    };
    default = { };
    description = ''
      veth pairs. A veth pair is two linked interfaces, its ends, and each end is on the
      host or in a namespace declared in `networking.namespaces`. An end's attribute
      name, `<end>`, is its interface name, unless the end sets `name`.

      Configure an end's addresses in its `interface`, or in the `networking.interfaces`
      of wherever the end is.

      `veth-<pair>.service` creates the pair when its namespaces start, and deletes it
      when one of them stops. A pair with an end in a disabled namespace isn't created.
    '';
    example = lib.literalExpression ''
      {
        vpn = {
          ve-vpn = {
            namespace = "vpn";
            name = "ve-vpn-host"; # overrides the name
            interface.ipv4.addresses = [ { address = "10.250.0.2"; prefixLength = 30; } ];
          };
          ve-vpn-host.interface.ipv4.addresses = [ { address = "10.250.0.1"; prefixLength = 30; } ];
        };
      }
    '';
  };
}
