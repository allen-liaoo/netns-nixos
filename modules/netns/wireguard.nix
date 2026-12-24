# Host-level WireGuard with interfaceNamespace = <declared namespace>: the UDP
# socket stays on the host and the interface goes in the namespace. This adds
# the ordering upstream lacks. (WireGuard declared inside a namespace's
# `config` is harvested instead and runs entirely in the namespace.)
{ config, lib, ... }:
let
  namespaces = import ./lib/namespaces.nix { inherit lib; };
  inherit (namespaces) anchor preTarget firewallTarget;

  enabled = namespaces.enabledNamespaces config.networking.namespaces;
in
{
  config = lib.mkIf (enabled != { }) {
    systemd.services = lib.mkMerge (
      lib.mapAttrsToList (
        i: w:
        let
          n = w.interfaceNamespace;
        in
        lib.optionalAttrs (n != null && enabled ? ${n}) {
          "wireguard-${i}" = {
            bindsTo = [ (anchor n) ];
            # The interface appears after the namespace's firewall.
            after = [
              (anchor n)
              (firewallTarget n)
            ];
            before = [ (preTarget n) ];
            wantedBy = [ (preTarget n) ];
          };
        }
      ) config.networking.wireguard.interfaces
    );
  };
}
