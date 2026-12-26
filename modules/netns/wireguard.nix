# WireGuard's namespace options naming a declared namespace, which upstream
# doesn't order its units after:
#
# - Host-level WireGuard with interfaceNamespace = <declared namespace>: the
#   UDP socket stays on the host and the interface goes in the namespace.
# - WireGuard in a namespace's `config` (harvested, so it runs in that
#   namespace) whose socketNamespace or interfaceNamespace names another
#   declared namespace: its unit runs `ip netns exec <other>`, so it needs
#   that namespace to exist, and goes when it does.
{ config, lib, ... }:
let
  namespaces = import ./lib/namespaces.nix { inherit lib; };
  inherit (namespaces) anchor preTarget firewallTarget;

  enabled = namespaces.enabledNamespaces config.networking.namespaces;

  # Host-level WireGuard interface `i` (`w`), when it's moved into a declared
  # namespace.
  hostInterface =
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
    };

  # WireGuard interface `i` (`w`) in namespace `n`'s config, when its unit is
  # harvested and its namespace options name other declared namespaces.
  # "init" already means `n` itself (rootNamespaceIs in lib/base.nix). The
  # unit belongs to each of them as well as to `n`, so it also starts with
  # each, as a veth pair's unit does with both of its namespaces. It isn't
  # before their pre targets: the interface isn't in them.
  configInterface =
    n: ns: i: w:
    let
      others = lib.filter (m: m != null && m != n && enabled ? ${m}) [
        w.socketNamespace
        w.interfaceNamespace
      ];
    in
    lib.optionalAttrs (others != [ ] && ns.harvested ? "wireguard-${i}") {
      ${ns.unitMap."wireguard-${i}"} = {
        bindsTo = map anchor others;
        after = map anchor others;
        wantedBy = map preTarget others;
      };
    };

  # Every namespace's config interfaces, for configInterface.
  configInterfaces = lib.concatLists (
    lib.mapAttrsToList (
      n: ns: lib.mapAttrsToList (configInterface n ns) ns.eval.config.networking.wireguard.interfaces
    ) enabled
  );
in
{
  config = lib.mkIf (enabled != { }) {
    systemd.services = lib.mkMerge (
      lib.mapAttrsToList hostInterface config.networking.wireguard.interfaces ++ configInterfaces
    );
  };
}
