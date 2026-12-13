# systemd.services.<name>.networkNamespace: runs a host service inside a
# declared namespace (a "consumer"), seeing what the namespace's own
# services see.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  units = import ./lib/units.nix { inherit lib; };
  inherit (units) anchor onlineTarget upTarget;

  enabled = units.enabledNamespaces config.networking.namespaces;

  # The namespace's pre-network units (i.e. the firewall), if consumers
  # require them: a consumer doesn't start without them and stops with
  # them. BindsTo= needs a direct After= for that, even though the order
  # already follows from the online target.
  requiredFirewall = n: lib.optionals enabled.${n}.requireFirewall (units.preNetworkUnits n enabled.${n});

  consumer = n: {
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
      NetworkNamespacePath = units.nsPath n;
      BindReadOnlyPaths = lib.optional (
        enabled.${n}.nameservers != [ ]
      ) "/etc/netns/${n}/resolv.conf:/etc/resolv.conf";
      BindPaths =
        lib.optional (units.useNsncd config) "/run/nscd-netns/${n}:/run/nscd"
        # The namespace's own /run and /var/lib directories (dhcpcd's control
        # socket, ...), as its harvested services see them. "-": a directory
        # that doesn't exist yet is skipped.
        ++ lib.concatMap (
          svc:
          map (d: "-/run/nixos-netns/${n}/${d}:/run/${d}") (units.asList (svc.serviceConfig.RuntimeDirectory or [ ]))
          ++ map (d: "-/var/lib/nixos-netns/${n}/${d}:/var/lib/${d}") (
            units.asList (svc.serviceConfig.StateDirectory or [ ])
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
          };
          config = lib.mkIf (config.networkNamespace != null && enabled ? ${config.networkNamespace}) (
            consumer config.networkNamespace
          );
        }
      )
    );
  };

  # A name that isn't an enabled namespace gets no consumer config above, so
  # the service would silently run on the host, unconfined.
  config.assertions = lib.mapAttrsToList (s: svc: {
    assertion = enabled ? ${svc.networkNamespace};
    message = "systemd.services.${s}.networkNamespace: \"${svc.networkNamespace}\" isn't an enabled namespace in networking.namespaces.";
  }) (lib.filterAttrs (_: svc: svc.networkNamespace != null) config.systemd.services);
}
