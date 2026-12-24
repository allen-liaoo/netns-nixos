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
  namespaces = import ./lib/namespaces.nix { inherit lib; };
  nested = import ./lib/nested.nix { inherit lib; };
  unsupported = import ./lib/unsupported.nix { inherit lib; };
  harvest = import ./lib/harvest.nix { inherit lib; };
  inherit (namespaces) anchor preTarget networkTarget onlineTarget;

  enabled = namespaces.enabledNamespaces config.networking.namespaces;
  ip = "${pkgs.iproute2}/bin/ip";

  unitsLib = import ./lib/unit { inherit lib; };
  nsUnits = lib.mapAttrs (
    n: _:
    unitsLib {
      hostConfig = config;
      nsName = n;
    }
  ) enabled;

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

  # A drop-in only extends a unit file of the same name, and a harvested
  # unit's copy is renamed. So a harvested unit that NixOS made a drop-in
  # (on a unit file systemd or a package ships) would extend nothing on the
  # host, unless its base comes along (unitsNeedingOwnFile in lib/unit/checks.nix).
  dropInMessage =
    n: ns: u:
    "networking.namespaces.${n}.config: ${u} can't run in the namespace, because it's a drop-in that would extend nothing there. A drop-in only extends a unit file of the same name that systemd or a package ships, and the namespace's copy is renamed to ${nsUnits.${n}.mapUnitName u}. Run the service on the host with systemd.services.<name>.networkNamespace = \"${n}\" instead.";

  # Harvested units that NixOS always makes drop-ins (overrideStrategy =
  # "asDropin"), known at evaluation time.
  alwaysDropIns =
    n: ns:
    lib.attrNames (
      lib.filterAttrs (_: v: v.overrideStrategy == "asDropin") nsUnits.${n}.unitsNeedingOwnFile
    );

  # With the default overrideStrategy, NixOS makes a unit a drop-in when
  # systemd or a package ships a unit file of that name, which is only known
  # when the units are built (generateUnits in systemd-lib.nix). This check
  # builds the nested evaluation's unit directory and reads NixOS's decision
  # there: a drop-in is <unit>.d/overrides.conf.
  dropInCheck =
    n: ns:
    let
      dir = ns.eval.config.environment.etc."systemd/system".source;
    in
    pkgs.runCommand "netns-${n}-harvested-unit-files" { } ''
      failed=0
      ${lib.concatMapStrings (u: ''
        if [ -e ${dir}/${lib.escapeShellArg u}.d/overrides.conf ]; then
          echo ${lib.escapeShellArg (dropInMessage n ns u)} >&2
          failed=1
        fi
      '') (lib.attrNames nsUnits.${n}.unitsNeedingOwnFile)}
      if [ "$failed" != 0 ]; then exit 1; fi
      touch "$out"
    '';

  forEachNamespace = f: lib.mapAttrsToList f enabled;
in
{
  config = lib.mkIf (enabled != { }) {
    # The nested evaluation's assertions and warnings surface on the host,
    # except those of non-networking NixOS modules (harvest.passedOnDefs).
    assertions = lib.concatLists (
      forEachNamespace (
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
        ++ map (u: {
          assertion = false;
          message = dropInMessage n ns u;
        }) (alwaysDropIns n ns)
        ++ map (i: {
          assertion = false;
          message = "networking.namespaces.${n}.config: ${i.unit} depends on ${i.entry} through ${i.directive}=, but the namespace's config doesn't enable ${i.entry}; only the host's does. Keeping the dependency would tie ${i.unit} to the host's ${i.entry}, and dropping it would change what ${i.unit} does, because ${i.directive}= doesn't ignore a missing unit. Remove the dependency from ${i.unit}, or run the service on the host with systemd.services.<name>.networkNamespace = \"${n}\".";
        }) nsUnits.${n}.missingRequired
      )
    );
    warnings = lib.concatLists (
    forEachNamespace (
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
        ++ map (
          i:
          let
            relation =
              {
                wantedBy = "wanted by";
                requiredBy = "required by";
                upheldBy = "upheld by";
              }
              .${i.option};
          in
          "networking.namespaces.${n}.config: ${i.unit} is ${relation} ${i.entry}, a host unit, but a host unit can't start the namespace's units. Starting one would also bring up the namespace, so ${namespaces.upTarget n} starts ${i.unit} instead, whenever the namespace comes up. To start it with ${i.entry}, run it on the host with systemd.services.<name>.networkNamespace = \"${n}\"."
        ) nsUnits.${n}.pulledInByHostUnits
        ++ lib.concatLists (
          lib.mapAttrsToList (
            u: refs:
            map (
              r:
              "networking.namespaces.${n}.config: the scripts of ${u} refer to ${r}, so they can't reach the namespace's ${r}. A script finds a unit by its name when the script runs (for example, with systemctl), and the namespace's unit is named ${nsUnits.${n}.mapUnitName r} on the host. To reach it, use that name in the script."
            ) refs
          ) nsUnits.${n}.scriptReferences
        )
      )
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
      # Every creator unit's runtime directory (creatorDir in
      # lib/namespaces.nix). A veth unit is a creator unit in two
      # namespaces, so the list is made unique.
      ++ [
        (lib.pipe enabled [
          (lib.mapAttrsToList (n: _: lib.attrValues (nsUnits.${n}.interfaceCreators utils)))
          lib.concatLists
          lib.unique
          (map (
            c:
            lib.nameValuePair (lib.removeSuffix ".service" c) {
              serviceConfig.RuntimeDirectory = [ (namespaces.creatorDir c) ];
            }
          ))
          lib.listToAttrs
        ])
      ]
      ++ forEachNamespace (
        n: ns:
        nsUnits.${n}.harvestedServices (namespaces.useNsncd config) (nsUnits.${n}.interfaceCreators utils)
        // {
          "netns@${n}" = {
            overrideStrategy = "asDropin";
            wantedBy = [ "multi-user.target" ];
          };
        }
      )
    );

    # The namespace's copies of root's targets, in root's order:
    # pre -> network -> online, and up (multi-user.target) wanting it all.
    # A target is implicitly after the units it wants, so each one waits
    # for what upstream hangs off its root counterpart.
    systemd.targets = lib.mkMerge (
      lib.concatLists (
        forEachNamespace (n: ns: [
          nsUnits.${n}.harvestedTargetUnits
          {
            "netns-${n}-pre" = {
              description = "Before netns ${n} interfaces are configured";
              bindsTo = [ (anchor n) ];
              after = [ (anchor n) ];
            };
            # Active while the firewall is. Started with the pre target, so
            # it orders the creator units after the firewall whenever the
            # namespace comes up.
            "netns-${n}-firewall" = {
              description = "netns ${n}'s firewall is loaded";
              wantedBy = [ (preTarget n) ];
              bindsTo = [ (anchor n) ] ++ nsUnits.${n}.preNetworkUnits;
              after = [ (anchor n) ] ++ nsUnits.${n}.preNetworkUnits;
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
        ])
      )
    );

    system.checks = forEachNamespace dropInCheck;

    # Bind-mounted over /run/nixos/network in every harvested service.
    systemd.tmpfiles.rules = forEachNamespace (n: _: "d /run/nixos/netns/${n}/network 0755 root root -");
  };
}
