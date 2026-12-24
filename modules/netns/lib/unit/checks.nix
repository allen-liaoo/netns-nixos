# One namespace's checks: what the warnings, assertions and the drop-in build
# check about its harvested units are computed from. Opened for one
# namespace, like every file in lib/unit (see default.nix).
{ lib }:
{
  hostConfig,
  nsName,
}:
let
  systemd = import ../systemd.nix { inherit lib; };
  namespaces = import ../namespaces.nix { inherit lib; };
  names = import ./names.nix { inherit lib; } { inherit hostConfig nsName; };
  inherit (systemd)
    unitNameDirectives
    toleratesMissingUnits
    pulledInByOptions
    directiveUnits
    ;
  inherit (namespaces) specialTargets;
  inherit (names)
    harvestedUnits
    isInstanceOfHarvested
    isNamespaceUnitName
    kindOf
    ;
  # The namespace's options (networking.namespaces.<nsName>).
  config = hostConfig.networking.namespaces.${nsName};
in
{
  # For each harvested service whose scripts name a unit that has another
  # name on the host (one of the root targets the namespace has its own copy
  # of, or one of the namespace's own units), the names they use (nested
  # names, with suffix): { "<name>.service" = [ "<unit>" ... ]; }.
  #
  # A script reaches a unit by name at runtime (systemctl), and the host's
  # systemd knows the renamed unit only by its host name, so these names
  # can't work. Names that aren't renamed keep their host meaning, as in unit
  # files, so they're left alone. The scripts are the merged script options
  # and the Exec* settings, as text; names built at runtime can't be seen.
  scriptReferences =
    let
      scriptOptions = [
        "script"
        "preStart"
        "postStart"
        "reload"
        "preStop"
        "postStop"
      ];
      textsOf =
        svc:
        map (o: svc.${o} or "") scriptOptions
        ++ lib.pipe svc.serviceConfig [
          (lib.filterAttrs (key: _: lib.hasPrefix "Exec" key))
          lib.attrValues
          (lib.concatMap lib.toList)
          (lib.filter builtins.isString)
        ];
      # The words of a text that could be unit names: runs of the characters
      # unit names are made of.
      wordsOf = text: lib.filter builtins.isString (builtins.split "[^A-Za-z0-9:_.@\\-]+" text);
      # Whether word `w` names a unit that has another name on the host.
      isRenamed = w: specialTargets nsName ? ${w} || isNamespaceUnitName w;
    in
    lib.filterAttrs (_: refs: refs != [ ]) (
      lib.mapAttrs' (
        u: svc:
        lib.nameValuePair "${u}.service" (
          lib.pipe (textsOf svc) [
            (lib.concatMap wordsOf)
            (lib.filter isRenamed)
            lib.unique
          ]
        )
      ) config.harvested
    );

  # The harvested units that need a unit file of their own on the host, by
  # nested name with suffix, with their merged definitions. That's every
  # harvested unit except two kinds, which extend a unit the host has: those
  # that merge into the namespace's own targets (specialTargets), and
  # instances of a harvested template, which extend the renamed template.
  unitsNeedingOwnFile =
    lib.filterAttrs (
      u: _: !(specialTargets nsName ? ${u}) && !isInstanceOfHarvested u
    ) harvestedUnits;

  # The references to the units only the host has in directives that don't
  # tolerate a missing unit, as
  # [ { unit = "<name>.<type>"; directive = "Requires"; entry = "<unit>"; } ].
  missingRequired =
    let
      # The directives that don't tolerate a missing unit.
      checked = lib.subtractLists toleratesMissingUnits unitNameDirectives;
      # The units only the host has that harvested unit `unit` (merged
      # definition `v`) names in `directive`. Targets have no serviceConfig.
      hostOnlyIn =
        unit: v: directive:
        lib.pipe (directiveUnits v.unitConfig directive ++ directiveUnits (v.serviceConfig or { }) directive) [
          (lib.filter (u: kindOf u == "hostOnly"))
          (map (entry: { inherit unit directive entry; }))
        ];
    in
    lib.concatLists (
      lib.mapAttrsToList (unit: v: lib.concatMap (hostOnlyIn unit v) checked) harvestedUnits
    );

  # The units that pull a harvested unit in and are host units other than
  # targets, as
  # [ { unit = "<name>.<type>"; option = "wantedBy"; entry = "<unit>"; } ].
  # The namespace has no counterpart for "start with that host service", so
  # transformDirectiveEntry starts such a unit with the namespace instead.
  pulledInByHostUnits =
    let
      # Whether nested unit name `u` is a host unit (kindOf) other than a
      # target. A target such as sysinit.target keeps its meaning under the
      # namespace's up target, so it isn't warned about.
      isHostNonTarget =
        u:
        let
          kind = kindOf u;
        in
        (kind == "host" || kind == "hostOnly") && !lib.hasSuffix ".target" u;
      # The host units other than targets that harvested unit `unit` (merged
      # definition `v`) names in `option`.
      hostUnitsIn =
        unit: v: option:
        lib.pipe v.${option} [
          (lib.filter isHostNonTarget)
          (map (entry: { inherit unit option entry; }))
        ];
    in
    lib.concatLists (
      lib.mapAttrsToList (unit: v: lib.concatMap (hostUnitsIn unit v) pulledInByOptions) (
        harvestedUnits
      )
    );
}
