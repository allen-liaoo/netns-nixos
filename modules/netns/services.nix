# systemd.services.<name>.networkNamespace: runs a host service inside a
# declared namespace (an "attached service"), seeing what the namespace's
# own services see.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  namespaces = import ./lib/namespaces.nix { inherit lib; };
  inherit (namespaces) anchor onlineTarget upTarget;
  inherit (import ./lib/systemd.nix { inherit lib; }) asList;

  enabled = namespaces.enabledNamespaces config.networking.namespaces;

  unitsLib = import ./lib/unit { inherit lib; };
  nsUnits = lib.mapAttrs (
    n: _:
    unitsLib {
      hostConfig = config;
      nsName = n;
    }
  ) enabled;

  # The firewall target an attached service is bound to if the namespace has
  # requireFirewall (see requiredFirewall in lib/unit/rebuilding.nix)
  requiredFirewall = n: nsUnits.${n}.requiredFirewall;

  # The definitions that attach a service to namespace n
  attachService = n: {
    bindsTo = [ (anchor n) ] ++ requiredFirewall n;
    # The whole namespace, including its firewall, not only what's needed
    # to be online.
    wants = [ (upTarget n) ];
    after = [
      (anchor n)
      (onlineTarget n)
    ]
    ++ requiredFirewall n;
    serviceConfig = {
      NetworkNamespacePath = namespaces.nsPath n;
      BindReadOnlyPaths = lib.optional (
        enabled.${n}.nameservers != [ ]
      ) "/etc/netns/${n}/resolv.conf:/etc/resolv.conf";
      BindPaths =
        lib.optional (namespaces.useNsncd config) "${namespaces.nscdDir n}:/run/nscd"
        # The namespace's own /run and /var/lib directories (dhcpcd's control
        # socket, ...), as its harvested services see them. "-": a directory
        # that doesn't exist yet is skipped.
        ++ lib.concatMap (
          svc:
          map (d: "-/run/nixos-netns/${n}/${d}:/run/${d}") (asList (svc.serviceConfig.RuntimeDirectory or [ ]))
          ++ map (d: "-/var/lib/nixos-netns/${n}/${d}:/var/lib/${d}") (
            asList (svc.serviceConfig.StateDirectory or [ ])
          )
        ) (lib.attrValues enabled.${n}.harvested);
    };
  };
in
{
  options.systemd.services = mkOption {
    type = types.attrsOf (
      types.submodule (
        { config, ... }:
        {
          options.networkNamespace = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "vpn";
            description = ''
              Name of a namespace declared in `networking.namespaces` to run this service in.
              The service starts once the namespace is online, uses its nameservers, and
              stops when the namespace stops, or its firewall does (see `requireFirewall`).
              Starting the service starts the namespace.

              A name that isn't an enabled namespace, such as a typo, fails evaluation.
              Otherwise nothing would attach the service, and it would run on the host,
              with the host's network.

              The service resolves names inside the namespace, with the namespace's
              nameservers (no DNS leaks), as long as:

              - the namespace's `config` sets `networking.nameservers`. Otherwise the
                service keeps the host's `/etc/resolv.conf`, and uses the host's nameservers
                (see the namespace's `nameservers`);
              - the host keeps NixOS's default name service cache, nsncd. With glibc's nscd
                (`services.nscd.enableNsncd = false`), the namespace gets no cache of its
                own, and every glibc lookup goes to the host's nscd, which resolves on the
                host, with the host's DNS.

              Some lookups leak to the host whatever the configuration. A network namespace
              doesn't hide files, so a host daemon that resolves names can still be reached
              through its socket file, and it resolves them on the host, with the host's
              DNS:

              - D-Bus calls to systemd-resolved (`org.freedesktop.resolve1`), on a host
                that runs it: `resolvectl`, and programs that use resolved's API directly.
              - Calls to avahi's socket (`avahi-resolve`, `avahi-browse`), on a host that
                runs avahi.
            '';
          };
          config = lib.mkIf (config.networkNamespace != null && enabled ? ${config.networkNamespace}) (
            attachService config.networkNamespace
          );
        }
      )
    );
  };

  # A name that isn't an enabled namespace isn't attached above, so
  # the service would silently run on the host, unconfined.
  config.assertions = lib.mapAttrsToList (s: svc: {
    assertion = enabled ? ${svc.networkNamespace};
    message = "systemd.services.${s}.networkNamespace: \"${svc.networkNamespace}\" isn't an enabled namespace in networking.namespaces.";
  }) (lib.filterAttrs (_: svc: svc.networkNamespace != null) config.systemd.services);
}
