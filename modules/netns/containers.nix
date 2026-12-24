# containers.<name>.networkNamespaceName = <declared namespace>: a NixOS
# container that runs in the namespace. Upstream's networkNamespace takes a
# path and only passes it to nspawn, so it can't know which unit creates the
# namespace. This sets that path and attaches container@<name> like any
# service with networkNamespace: ordered after the namespace is online, bound
# to it and its firewall, and given its resolv.conf, which the container's
# preStart copies in. (The same gap wireguard.nix fills for interfaceNamespace.)
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  namespaces = import ./lib/namespaces.nix { inherit lib; };

  enabled = namespaces.enabledNamespaces config.networking.namespaces;
  inNamespace = lib.filterAttrs (_: c: c.networkNamespaceName != null) config.containers;
in
{
  options.containers = mkOption {
    type = types.attrsOf (
      types.submodule (
        { config, ... }:
        {
          options.networkNamespaceName = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "vpn";
            description = ''
              The namespace to run this container in, by its name in `networking.namespaces`.
              It sets `networkNamespace` to the namespace's path, `/run/netns/<name>`, and
              attaches `container@<name>.service` to the namespace, as
              `systemd.services.<name>.networkNamespace` does for a service. A name that
              isn't an enabled namespace fails evaluation.

              Use this option rather than setting `networkNamespace` to the path yourself.
              With the path alone, the container enters the namespace, but nothing ties the
              container to the unit that creates the namespace, so the container:

              - can start at boot before the namespace exists, and fail;
              - keeps running in the old namespace when the namespace is deleted and created
                again, cut off from the new namespace's interfaces and firewall;
              - gets the host's DNS, because `container@<name>.service` copies the host's
                `/etc/resolv.conf` into the container when it starts.

              With this option, the container starts once the namespace is online, stops
              with the namespace and its firewall (see `requireFirewall`), and gets the
              namespace's `resolv.conf` instead. Like `networkNamespace`, this option can't
              be combined with `privateNetwork` or `interfaces`.

              The container shares the namespace's network, so the container's own NixOS
              networking runs in the namespace too:

              - The container's firewall, on by default, replaces the namespace's rules,
                because both write the same nftables table (`nixos-fw`). `requireFirewall`
                doesn't notice, because the namespace's firewall unit stays active. So set
                `networking.firewall.enable = false` in the container, leave its
                `networking.nat` off, and put its rules in the namespace's `config`.
              - The container's `networking.interfaces` would act on the namespace's
                interfaces. That's untested.
            '';
          };
          config.networkNamespace = lib.mkIf (config.networkNamespaceName != null) (
            namespaces.nsPath config.networkNamespaceName
          );
        }
      )
    );
  };

  config = lib.mkIf (inNamespace != { }) {
    # Only for an enabled namespace: otherwise the assertion below reports
    # the container, not a second time as container@<name>'s networkNamespace.
    systemd.services = lib.mapAttrs' (
      c: cfg: lib.nameValuePair "container@${c}" { networkNamespace = cfg.networkNamespaceName; }
    ) (lib.filterAttrs (_: cfg: enabled ? ${cfg.networkNamespaceName}) inNamespace);

    assertions = lib.mapAttrsToList (c: cfg: {
      assertion = enabled ? ${cfg.networkNamespaceName};
      message = "containers.${c}.networkNamespaceName: \"${cfg.networkNamespaceName}\" isn't an enabled namespace in networking.namespaces.";
    }) inNamespace;
  };
}
