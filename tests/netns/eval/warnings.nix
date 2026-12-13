# Warnings for configuration with no effect, or a surprising one.
#
# lab: DHCP, on a host that keeps the default hostname.
# ignored: options that have no effect in a namespace.
{ lib, ... }:
{
  module = {
    networking.namespaces.lab = {
      interfaces = [ "eth2" ];
      config.networking.interfaces.eth2.useDHCP = true;
    };
    networking.namespaces.ignored = {
      veths.ve-ign.peer.name = "ve-ign-host";
      config = {
        networking.interfaces.ve-ign.wakeOnLan.enable = true;
        networking.hostName = "elsewhere";
        systemd.network.netdevs."50-d0".netdevConfig = {
          Name = "d0";
          Kind = "dummy";
        };
      };
    };
  };

  tests =
    { cfg, ... }:
    let
      # Namespaces whose config got a warning starting with `prefix`.
      warnedNamespaces =
        prefix:
        lib.unique (
          lib.concatMap (
            w:
            let
              m = builtins.match "networking\\.namespaces\\.([^.]+)\\.config: (.*)" w;
            in
            lib.optional (m != null && lib.hasPrefix prefix (lib.elemAt m 1)) (lib.head m)
          ) cfg.warnings
        );
    in
    {
      # The hostname belongs to the UTS namespace, which is the host's, so a
      # namespace's DHCP lease can rename the host. Only lab runs DHCP.
      testDhcpHostnameWarningOnlyWhereDhcpRuns = {
        expr = warnedNamespaces "networking.dhcpcd.setHostname";
        expected = [ "lab" ];
      };

      # A namespace's hostName defaults to the host's, so only a different
      # one (in ignored) is ignored and warned about.
      testHostNameWarningOnlyWhenChanged = {
        expr = warnedNamespaces "networking.hostName";
        expected = [ "ignored" ];
      };

      # Options that evaluate fine but have no effect in a namespace;
      # without a warning, the user wouldn't notice.
      testIgnoredOptionsWarn = {
        expr = lib.sort lib.lessThan (
          map (lib.removePrefix "networking.namespaces.ignored.config: ") (
            lib.filter (lib.hasPrefix "networking.namespaces.ignored.config: ") cfg.warnings
          )
        );
        expected = lib.sort lib.lessThan [
          "networking.interfaces.ve-ign: macAddress, mtu and wakeOnLan are applied by udev .link files, which never apply to interfaces created inside a namespace."
          "networking.hostName is ignored: a network namespace shares the host's hostname (\"nixos\")."
          "systemd.network.netdevs.50-d0 is read by systemd-networkd, which doesn't run in a namespace."
        ];
      };
    };
}
