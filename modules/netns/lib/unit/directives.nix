# One namespace's directives that name units: how each entry of a harvested
# unit's directives is mapped to the host. Opened for one namespace, like
# every file in lib/unit (see default.nix).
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
  inherit (namespaces)
    networkTarget
    upTarget
    ;
  inherit (names)
    kindOf
    isHarvestedService
    canonicalName
    mapUnitName
    ;
in
rec {
  # Input: a harvested unit's merged definition `unit`, the name of one of
  # `unit`'s directives that list units (`directive`), and one unit name
  # listed in that directive (`entry`). The directive is one of
  # unitNameDirectives (After, Requires, ...) or one of pulledInByOptions
  # (wantedBy, requiredBy, upheldBy, for systemd's WantedBy= and so on).
  # Output: the unit names that replace `entry` in that directive on the
  # host.
  transformDirectiveEntry =
    unit: directive: entry:
    let
      isPulledInBy = lib.elem directive pulledInByOptions;
      # Whether `unit` is bound to `entry` (BindsTo=), by any of entry's
      # names, and `entry` is a harvested service: `unit` is built on what
      # `entry` creates.
      isBuiltOn =
        isHarvestedService entry
        && lib.elem (canonicalName entry) (map canonicalName (directiveUnits unit.unitConfig "BindsTo"));
    in
    {
      # One of root's targets: the namespace's copy of it.
      special = [ (mapUnitName entry) ];

      # One of the namespace's own units: its prefixed name. A unit wanted by
      # a harvested service it's built on (a VLAN by its bridge's netdev unit)
      # configures part of the namespace's networking, so the namespace's
      # network target wants it too.
      harvested = [
        (mapUnitName entry)
      ]
      ++ lib.optional (directive == "wantedBy" && isBuiltOn) (networkTarget nsName);

      # An interface's device unit stands for a device the host's udev
      # reports. udev never reports the namespace's interfaces, so the name
      # means a host interface of the same name, or nothing, and a dependency
      # on it would let host device events start or stop the namespace's
      # units: it's dropped. The interfaces the module provides have creator
      # units, which `unit` follows instead (harvestedServices). A unit
      # wanted by an interface's device configures that interface, which is
      # part of the namespace's networking, so the namespace's network target
      # wants it instead.
      netDevice = lib.optional (directive == "wantedBy") (networkTarget nsName);

      # /dev/net/tun is a host device: dropped, as for a device unit.
      tunDevice = [ ];

      # A unit only the host has: the namespace's own system doesn't have
      # it. A directive that does nothing for a missing unit drops it, which
      # keeps its meaning. In a directive that pulls `unit` in, the namespace's
      # up target takes its place, as for any host unit (below): `unit` was
      # meant to be started, so it still starts once the namespace is up. In
      # the other directives it stays, and evaluation fails
      # (missingRequired).
      hostOnly =
        if lib.elem directive toleratesMissingUnits then
          [ ]
        else if isPulledInBy then
          [ (upTarget nsName) ]
        else
          [ entry ];

      # Any other unit keeps its host meaning, except in a directive that
      # pulls `unit` in. A host unit there would start `unit`, and with it
      # the namespace, since every harvested unit is bound to netns@<n>. Only
      # the namespace decides when it comes up, so the namespace's up target
      # takes the host unit's place. For a boot target (sysinit.target), that
      # keeps the meaning "start as the system comes up".
      host = if isPulledInBy then [ (upTarget nsName) ] else [ entry ];
    }
    .${kindOf entry};

  # A section of harvested unit `unit` (its unitConfig or serviceConfig),
  # with every directive that names units mapped (transformDirectiveEntry).
  # The section's other settings are kept as they are.
  mapDirectives =
    unit: section:
    lib.mapAttrs (
      key: v:
      if lib.elem key unitNameDirectives then
        lib.concatMap (transformDirectiveEntry unit key) (directiveUnits section key)
      else
        v
    ) section;

  # One of harvested unit `unit`'s pulledInByOptions (`option`), mapped
  # (transformDirectiveEntry). Several host units can each become the
  # namespace's up target, so the result is deduplicated.
  mapPulledInBy =
    unit: option:
    lib.unique (lib.concatMap (transformDirectiveEntry unit option) unit.${option});
}
