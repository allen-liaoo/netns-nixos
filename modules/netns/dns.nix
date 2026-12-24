# Name resolution in a namespace: its own resolv.conf from its
# `nameservers` and `search`, and, when the host uses nsncd, its own nsncd,
# so lookups by glibc resolve inside the namespace.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  namespaces = import ./lib/namespaces.nix { inherit lib; };
  inherit (namespaces) anchor onlineTarget;

  enabled = namespaces.enabledNamespaces config.networking.namespaces;
  nscd = config.systemd.services.nscd;
in
{
  config = lib.mkIf (enabled != { }) {
    environment.etc = lib.mkMerge (
      lib.mapAttrsToList (
        n: ns:
        lib.optionalAttrs (ns.nameservers != [ ]) {
          "netns/${n}/resolv.conf".text =
            lib.optionalString (ns.eval.config.networking.search != [ ]) "search ${lib.concatStringsSep " " ns.eval.config.networking.search}\n"
            + lib.concatMapStrings (s: "nameserver ${s}\n") ns.nameservers;
        }
      ) enabled
    );

    systemd.services = lib.mkIf (namespaces.useNsncd config) (
      lib.mapAttrs' (
        n: ns:
        lib.nameValuePair "netns-${n}-nsncd" {
          description = "nsncd for netns ${n}";
          bindsTo = [ (anchor n) ];
          after = [ (anchor n) ];
          wantedBy = [ (onlineTarget n) ];
          before = [ (onlineTarget n) ];
          # take nscd's path, so the host
          # doesn't derive a second, conflicting one for this unit
          environment = removeAttrs nscd.environment [ "PATH" ];
          inherit (nscd) path;
          serviceConfig = {
            inherit (nscd.serviceConfig) ExecStart User Group Environment;
            Type = "notify";
            Restart = "always";
            NetworkNamespacePath = namespaces.nsPath n;
            # Created by tmpfiles below, not RuntimeDirectory= (see nscdDir).
            BindPaths = [ "${namespaces.nscdDir n}:/run/nscd" ];
            BindReadOnlyPaths = [
              # Without the host's resolved or other NSS modules that would
              # resolve on the host.
              "${pkgs.writeText "nsswitch-netns.conf" (
                builtins.replaceStrings [ "hosts:" ] [ "hosts:     files myhostname dns\n#hosts:" ]
                  config.environment.etc."nsswitch.conf".text
              )}:/etc/nsswitch.conf"
            ]
            ++ lib.optional (ns.nameservers != [ ]) "/etc/netns/${n}/resolv.conf:/etc/resolv.conf";
          };
        }
      ) enabled
    );

    systemd.tmpfiles.rules = lib.mkIf (namespaces.useNsncd config) (
      lib.mapAttrsToList (
        n: _: "d ${namespaces.nscdDir n} 0755 ${nscd.serviceConfig.User} ${nscd.serviceConfig.Group} -"
      ) enabled
    );
  };
}
