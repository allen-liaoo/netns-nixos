# Each namespace itself: the netns@ unit that creates it, its copy of root's
# target chain, the units harvested from its nested evaluation, and the
# nested evaluation's assertions and warnings.
{
  config,
  lib,
  pkgs,
  modulesPath,
  utils,
  ...
}:
let
  units = import ./lib/units.nix { inherit lib; };
  nested = import ./lib/nested.nix { inherit lib; };
  unsupported = import ./lib/unsupported.nix { inherit lib; };
  harvest = import ./lib/harvest.nix { inherit lib; };
  veths = import ./lib/veths.nix { inherit lib; };
  inherit (units) anchor preTarget networkTarget onlineTarget;

  enabled = units.enabledNamespaces config.networking.namespaces;
  ip = "${pkgs.iproute2}/bin/ip";

  # Interface name -> its device unit's name, as upstream's units name it.
  device = i: "sys-subsystem-net-devices-${utils.escapeSystemdPath i}.device";
  # Input: namespace `n` and its options `ns`. Output: the creator units of
  # the interfaces put in it, as { "<device unit>" = "<creator unit>.service"; }.
  creators =
    n: ns:
    let
      creator = i: u: lib.nameValuePair (device i) "${u}.service";
    in
    lib.listToAttrs (
      # Veth ends in n.
      map (e: creator e.name (units.vethUnit e.pair)) (veths.endsIn config n)
      # Interfaces moved into n.
      ++ map (nic: creator nic (units.moveUnit n nic)) ns.interfaces
      # Host WireGuard with interfaceNamespace = n (wireguard.nix).
      ++ lib.mapAttrsToList (i: _: creator i "wireguard-${i}") (
        lib.filterAttrs (_: w: w.interfaceNamespace == n) config.networking.wireguard.interfaces
      )
      # WireGuard in n's config, when its unit is harvested (not with
      # networking.wireguard.useNetworkd). Upstream's deviceDependency
      # doesn't know WireGuard interfaces, so units on one name its device.
      ++ lib.pipe ns.eval.config.networking.wireguard.interfaces [
        lib.attrNames
        (lib.filter (i: ns.harvested ? "wireguard-${i}"))
        (map (i: creator i "netns-${n}-wireguard-${i}"))
      ]
    );

  # The nested evaluation with no user modules. The base module only reads
  # host-wide values, so one baseline serves every namespace. It is only
  # used for the warning below.
  baseline =
    (nested.evalNs {
      hostConfig = config;
      inherit pkgs modulesPath;
    } "_baseline" [ ]).config.systemd.services;

  # Services the user's `config` enabled that are neither harvested nor part
  # of the baseline: they would silently not run.
  dropped =
    ns:
    lib.attrNames (
      lib.filterAttrs (
        u: svc: svc.enable && !(baseline.${u}.enable or false) && !(ns.harvested ? ${u})
      ) ns.eval.config.systemd.services
    );
in
{
  config = lib.mkIf (enabled != { }) {
    # The nested evaluation's assertions and warnings surface on the host,
    # except those of non-networking NixOS modules (harvest.passedOnDefs).
    assertions = lib.concatLists (
      lib.mapAttrsToList (
        n: ns:
        map (a: a // { message = "networking.namespaces.${n}.config: ${a.message}"; }) (
          harvest.passedOnDefs modulesPath ns.eval.options.assertions
        )
        ++ [
          # The networkd backend generates no services to harvest, only
          # config for a systemd-networkd that can't run in the namespace,
          # so none of the namespace's interfaces would be configured.
          {
            assertion = !ns.eval.config.networking.useNetworkd;
            message = "networking.namespaces.${n}.config: networking.useNetworkd is true inside the namespace config, but systemd-networkd can't run in a namespace, so none of its interfaces would be configured. Set it to false.";
          }
        ]
      ) enabled
    );
    warnings = lib.concatLists (
      lib.mapAttrsToList (
        n: ns:
        map (w: "networking.namespaces.${n}.config: ${w}") (
          harvest.passedOnDefs modulesPath ns.eval.options.warnings
        )
        ++ ns.unsupported
        ++ lib.optional (dropped ns != [ ]) (
          "networking.namespaces.${n}.config: these services don't run in the namespace: "
          + lib.concatMapStringsSep ", " (u: "${u}.service") (dropped ns)
          + ". Run them on the host with systemd.services.<name>.networkNamespace = \"${n}\", or add them to networking.namespaces.<n>.extraHarvest."
        )
        ++ map (m: "networking.namespaces.${n}.config: ${m}") (unsupported.advisoriesOf config ns)
      ) enabled
    );

    systemd.services = lib.mkMerge (
      [
        {
          "netns@" = {
            description = "Network namespace %i";
            restartIfChanged = false;
            # `ip netns add` uses /var/run/netns. /var/run is a symlink that
            # systemd-tmpfiles-setup creates, so on a fresh or ephemeral root
            # it doesn't exist before that.
            after = [
              "systemd-sysctl.service"
              "systemd-tmpfiles-setup.service"
            ];
            before = [ "shutdown.target" ];
            conflicts = [ "shutdown.target" ];
            unitConfig.DefaultDependencies = false;
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = "${pkgs.writeShellScript "netns-up" ''
                set -eu
                ns="$1"; p="/run/netns/$ns"
                if ! ${pkgs.util-linux}/bin/mountpoint -q "$p"; then
                  ${pkgs.coreutils}/bin/rm -f "$p"
                  ${ip} netns add "$ns"
                fi
                ${ip} -n "$ns" link set lo up
              ''} %i";
              ExecStop = "${pkgs.iproute2}/bin/ip netns delete %i";
            };
          };
        }
      ]
      ++ lib.mapAttrsToList (
        n: ns:
        units.harvestedServices (units.useNsncd config) (creators n ns) n ns
        // {
          "netns@${n}" = {
            overrideStrategy = "asDropin";
            wantedBy = [ "multi-user.target" ];
          };
        }
      ) enabled
    );

    # The namespace's copies of root's targets, in root's order:
    # pre -> network -> online, and up (multi-user.target) wanting it all.
    # A target is implicitly after the units it wants, so each one waits
    # for what upstream hangs off its root counterpart.
    systemd.targets = lib.mkMerge (
      lib.concatLists (
        lib.mapAttrsToList (n: ns: [
          (units.harvestedTargetUnits n ns)
          {
            "netns-${n}-pre" = {
              description = "Before netns ${n} interfaces are configured";
              bindsTo = [ (anchor n) ];
              after = [ (anchor n) ];
            };
            "netns-${n}-network" = {
              description = "netns ${n} network";
              # The namespace's interfaces hang off pre.
              wants = [ (preTarget n) ];
              bindsTo = [ (anchor n) ];
              after = [
                (anchor n)
                (preTarget n)
              ];
            };
            "netns-${n}-online" = {
              description = "netns ${n} is online";
              wants = [ (networkTarget n) ];
              bindsTo = [ (anchor n) ];
              after = [
                (anchor n)
                (networkTarget n)
              ];
            };
            "netns-${n}" = {
              description = "netns ${n} is up";
              wantedBy = [ "multi-user.target" ];
              wants = [ (onlineTarget n) ];
              bindsTo = [ (anchor n) ];
              after = [ (anchor n) ];
            };
          }
        ]) enabled
      )
    );

    # Bind-mounted over /run/nixos/network in every harvested service.
    systemd.tmpfiles.rules = lib.mapAttrsToList (n: _: "d /run/nixos/netns/${n}/network 0755 root root -") enabled;
  };
}
