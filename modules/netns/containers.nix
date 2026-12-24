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
              Name of a namespace declared in `networking.namespaces` to run this container
              in. Sets `networkNamespace` to `/run/netns/<name>`, and attaches
              `container@<name>.service` to the namespace like a service with
              `networkNamespace`.

              Prefer it to setting the `networkNamespace` path for a declared namespace. The
              path is only passed to systemd-nspawn, which doesn't know which unit creates
              the namespace, so the container:

              - can start at boot before the namespace exists, and fail;
              - keeps running in the old namespace when the namespace is deleted and created
                again. The old one lives on while a process is in it, cut off from the new
                one's interfaces and firewall;
              - gets the host's DNS, because `container@<name>.service` copies
                `/etc/resolv.conf` into the container when it starts.

              With this option, the container starts once the namespace is online, stops with
              it and with its firewall (see `requireFirewall`), and copies the namespace's
              `resolv.conf` instead. Like the path, it can't be combined with `privateNetwork`
              or `interfaces`. A name that isn't an enabled namespace fails evaluation.

              The container shares the namespace's network, and its own NixOS networking runs
              there too. Its firewall, on by default, writes the same nftables table
              (`nixos-fw`) as the namespace's and replaces the namespace's rules, and
              `requireFirewall` can't tell, because the namespace's firewall unit is still
              active. Set `networking.firewall.enable = false` (and leave `networking.nat`
              off) in the container, and put its rules in the namespace's `config`. The
              container's own `networking.interfaces` would also act on the namespace's
              interfaces; that's untested.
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
