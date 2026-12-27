# systemd.services.<name>.networkNamespace: runs a host service inside a
# declared namespace (an "attached service"), seeing what the namespace's
# own services see.
{
  config,
  lib,
  utils,
  ...
}:
let
  inherit (lib) mkOption types;
  namespaces = import ./lib/namespaces.nix { inherit lib; };
  inherit (namespaces) anchor onlineTarget upTarget;
  inherit (import ./lib/systemd.nix { inherit lib; }) asList dependencyOptionDirectives;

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

  # The service runs in namespace n, so the device unit of an interface the
  # namespace owns is replaced with the unit that creates or moves in the
  # interface: root's device unit never appears for it. The service's own dependency
  # options can't be read to redefine them, so this redefines the unitConfig
  # keys NixOS writes them into, only for options that name such a device.
  # Input: namespace name, the service's options. Output: unitConfig.
  deviceDirectivesOf =
    n: service:
    let
      # { "<device unit>" = "<creator unit>.service"; } for namespace n
      creatorOfDevice = nsUnits.${n}.interfaceCreators utils;
      translate = u: creatorOfDevice.${u} or u;
      namesOwnedDevice = option: lib.any (u: creatorOfDevice ? ${u}) service.${option};
      # The dependency options that name a device of the namespace's interfaces
      optionsToTranslate = lib.filter namesOwnedDevice (lib.attrNames dependencyOptionDirectives);
      translatedDirective =
        option:
        lib.nameValuePair dependencyOptionDirectives.${option} (
          lib.mkForce (toString (map translate service.${option}))
        );
    in
    lib.listToAttrs (map translatedDirective optionsToTranslate);

  # The definitions that attach a service to namespace n
  # Input: namespace name, the service's options.
  attachService = n: service: {
    unitConfig = deviceDirectivesOf n service;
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
              The namespace to run this service in, by its name in `networking.namespaces`.
              The service starts once the namespace is online, and stops when the namespace
              or its firewall stops (see `requireFirewall`). Starting the service also starts
              the namespace. A name that isn't an enabled namespace, such as a typo, fails
              evaluation, so the service can't end up running on the host.

              The service can depend on an interface in the namespace, such as a moved NIC,
              by its device unit (`sys-subsystem-net-devices-<interface>.device` in
              `requires`, `after` and the other dependency options). The module replaces that
              device unit with the unit that creates the interface or moves it in.

              The service looks names up inside the namespace, with the namespace's
              nameservers, as long as:

              - the namespace's `config` sets `networking.nameservers`. Otherwise the service
                keeps the host's `/etc/resolv.conf` and uses the host's nameservers.
              - the host keeps NixOS's default name service cache, nsncd. With glibc's nscd
                (`services.nscd.enableNsncd = false`), the namespace gets no cache of its
                own, so glibc sends every lookup to the host's nscd, which uses the host's
                DNS.

              Some lookups use the host's DNS whatever the configuration. A network namespace
              doesn't hide the host's files, so the service can still reach a host daemon
              through the daemon's socket file, and the daemon looks the name up on the host:

              - D-Bus calls to systemd-resolved (`org.freedesktop.resolve1`), on a host that
                runs it. `resolvectl` makes such calls, and so do programs that use resolved's
                API directly.
              - Calls to avahi's socket, on a host that runs avahi. `avahi-resolve` and
                `avahi-browse` make such calls.
            '';
          };
          config = lib.mkIf (config.networkNamespace != null && enabled ? ${config.networkNamespace}) (
            attachService config.networkNamespace config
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
