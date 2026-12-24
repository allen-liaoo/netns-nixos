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
    mapUnit
    ;
in
rec {
  # Input: a harvested unit's merged definition `unit`, a directive through
  # which `unit` names other units, and a name `u` it names there. A directive
  # is a directive in unitNameDirectives (After, Requires, ...) or one of
  # pulledInByOptions (wantedBy, requiredBy, upheldBy). Output: the host
  # names that take `u`'s place in that directive, which could none, one, or two.
  mapEntry =
    unit: directive: u:
    let
      kind = kindOf u;
      # Whether `unit` is bound to `u` (BindsTo=), by any of `u`'s names, and
      # `u` is a harvested service: `unit` is built on what `u` creates.
      isBuiltOn =
        isHarvestedService u
        && lib.elem (canonicalName u) (
          map (canonicalName) (directiveUnits unit.unitConfig "BindsTo")
        );
    in
    # A device unit stands for a device the host's udev reports. udev never
    # reports the namespace's interfaces, so the name means a host interface
    # of the same name, or nothing; /dev/net/tun is a host device. A
    # dependency on either would let host device events start or stop the
    # namespace's units, so it's dropped. The interfaces the module provides
    # have creator units, which `unit` follows instead (harvestedServices).
    if kind == "tunDevice" || (kind == "netDevice" && directive != "wantedBy") then
      [ ]
    # A unit wanted by an interface's device configures that interface,
    # which is part of the namespace's networking. So the namespace's
    # network target wants it
    else if kind == "netDevice" then
      [ (networkTarget nsName) ]
    # The same holds for a unit wanted by a harvested service it's built on
    # (a VLAN by its bridge's netdev unit): the network target wants it too.
    else if directive == "wantedBy" && isBuiltOn then
      [
        (mapUnit u)
        (networkTarget nsName)
      ]
    # A name means the unit of that name in the namespace's own system,
    # which doesn't have this unit. This directive does nothing for a
    # missing unit, so dropping the name keeps its meaning. In the other
    # directives, it fails evaluation (missingRequired).
    else if kind == "hostOnly" && lib.elem directive toleratesMissingUnits then
      [ ]
    # A host unit that pulls `unit` in would start it, and with it the
    # namespace, since every harvested unit is bound to netns@<n>. Only the
    # namespace decides when it comes up, so the namespace's up target takes
    # the host unit's place. For a boot target (sysinit.target), that keeps
    # the meaning "start as the system comes up". A unit only the host has
    # is handled the same way, rather than dropped like a missing unit in a
    # directive: `unit` was meant to be started, so it still starts once the
    # namespace is up.
    else if (kind == "host" || kind == "hostOnly") && lib.elem directive pulledInByOptions then
      [ (upTarget nsName) ]
    else
      [ (mapUnit u) ];

  # A section of harvested unit `unit` (its unitConfig or serviceConfig),
  # with every directive that names units mapped (mapEntry). The section's
  # other settings are kept as they are.
  mapDirectives =
    unit: section:
    lib.mapAttrs (
      key: v:
      if lib.elem key unitNameDirectives then
        lib.concatMap (mapEntry unit key) (directiveUnits section key)
      else
        v
    ) section;

  # One of harvested unit `unit`'s pulledInByOptions (`option`), mapped
  # (mapEntry). Several host units can each become the namespace's up
  # target, so the result is deduplicated.
  mapPulledInBy =
    unit: option:
    lib.unique (lib.concatMap (mapEntry unit option) unit.${option});
}
