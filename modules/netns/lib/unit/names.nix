# One namespace's unit names: what a name in its harvested units means, and
# what the namespace's units are called on the host. Opened for one
# namespace, like every file in lib/unit (see default.nix).
{ lib }:
{
  hostConfig,
  nsName,
}:
let
  veths = import ../veths.nix { inherit lib; };
  systemd = import ../systemd.nix { inherit lib; };
  namespaces = import ../namespaces.nix { inherit lib; };
  inherit (systemd)
    netDevice
    isNetDevice
    isTunDevice
    templateOf
    ;
  inherit (namespaces)
    moveUnit
    vethUnit
    specialTargets
    ;
  # The namespace's options (networking.namespaces.<nsName>).
  config = hostConfig.networking.namespaces.${nsName};
in
rec {
  # The interfaces this module puts in the namespace, each with the unit that
  # creates or moves it in, as { "<if>" = "<creator unit>.service"; }.
  creatorsByInterface =
    let
      creator = i: u: lib.nameValuePair i "${u}.service";
    in
    lib.listToAttrs (
      # Veth ends in the namespace.
      map (e: creator e.name (vethUnit e.pair)) (veths.endsIn hostConfig nsName)
      # Interfaces moved into the namespace.
      ++ map (nic: creator nic (moveUnit nsName nic)) config.interfaces
      # Host WireGuard with interfaceNamespace = the namespace (wireguard.nix).
      ++ lib.mapAttrsToList (i: _: creator i "wireguard-${i}") (
        lib.filterAttrs (_: w: w.interfaceNamespace == nsName) hostConfig.networking.wireguard.interfaces
      )
      # WireGuard in the namespace's config, when its unit is harvested (not
      # with networking.wireguard.useNetworkd). Upstream's deviceDependency
      # doesn't know WireGuard interfaces, so units on one name its device.
      ++ lib.pipe config.eval.config.networking.wireguard.interfaces [
        lib.attrNames
        (lib.filter (i: config.harvested ? "wireguard-${i}"))
        (map (i: creator i (lib.removeSuffix ".service" (mapUnitName "wireguard-${i}.service"))))
      ]
    );

  # Input: `utils` (the NixOS module argument). Output: creatorsByInterface
  # by each interface's device unit, as
  # { "<device unit>" = "<creator unit>.service"; }.
  interfaceCreators =
    utils: lib.mapAttrs' (i: unit: lib.nameValuePair (netDevice utils i) unit) creatorsByInterface;

  # The namespace's harvested services and targets, by nested name with
  # suffix, with their merged definitions: { "<name>.<type>" = <definition>; }.
  # The options harvested and harvestedTargets are keyed without suffix, as
  # in systemd.services.
  harvestedUnits =
    lib.mapAttrs' (u: lib.nameValuePair "${u}.service") config.harvested
    // lib.mapAttrs' (u: lib.nameValuePair "${u}.target") config.harvestedTargets;

  # Every name the namespace's harvested units have in the nested evaluation
  # (their own names and their aliases, with suffix), each with the unit's
  # own name: { "<name or alias>.<type>" = "<name>.<type>"; }.
  harvestedNames =
    let
      # Harvested unit `name`'s names (its own and its aliases), each paired
      # with its own name.
      namesOf = name: unit: map (alias: lib.nameValuePair alias name) ([ name ] ++ unit.aliases);
    in
    lib.pipe harvestedUnits [
      (lib.mapAttrsToList namesOf)
      lib.concatLists
      lib.listToAttrs
    ];

  # Nested unit name `u`, with an alias of a harvested unit replaced by the
  # unit's own name.
  canonicalName = u: harvestedNames.${u} or u;

  # Whether nested unit name `u` is an instance of a harvested template (or
  # of an alias of one). systemd loads such an instance from the template,
  # so it's the namespace's, whether or not it's defined itself.
  isInstanceOfHarvested =
    u: templateOf u != null && harvestedNames ? ${templateOf u};

  # ------------------------------------------------------ what a name names

  # Whether nested unit name `u` is a name of the namespace's own units: a
  # harvested unit, an alias of one, or an instance of a harvested template.
  # These names get the netns-<n>- prefix on the host.
  isNamespaceUnitName =
    u: harvestedNames ? ${u} || isInstanceOfHarvested u;

  # Input: nested unit name `u`. Output: what `u` names, one of:
  #   "special"   one of root's targets that the namespace has its own copy
  #               of (specialTargets);
  #   "harvested" one of the namespace's own units (isNamespaceUnitName);
  #   "netDevice" an interface's device unit (isNetDevice);
  #   "tunDevice" /dev/net/tun (isTunDevice);
  #   "hostOnly"  a unit only the host has;
  #   "host"      any other unit, which keeps its host meaning.
  # "hostOnly" is tested after the names the namespace renames, because a
  # renamed name never means the host's unit.
  kindOf =
    u:
    if specialTargets nsName ? ${u} then
      "special"
    else if isNamespaceUnitName u then
      "harvested"
    else if isNetDevice u then
      "netDevice"
    else if isTunDevice u then
      "tunDevice"
    else if hostOnlyUnits ? ${u} then
      "hostOnly"
    else
      "host";

  # Nested unit name `u` -> its name on the host. Only the special targets and
  # the namespace's own units are renamed.
  mapUnitName =
    u:
    (specialTargets nsName).${u}
      or (if isNamespaceUnitName u then "netns-${nsName}-${u}" else u);

  # Whether nested unit name `u` is a name of one of the namespace's own
  # services (isNamespaceUnitName). An alias names the unit it's an alias
  # of, so the type is read from the unit's own name.
  isHarvestedService =
    u:
    isNamespaceUnitName u && lib.hasSuffix ".service" (canonicalName u);

  # The units the host's config enables and the nested evaluation's doesn't,
  # as { "<name>.<type>" = true; }. Upstream's system doesn't have them, so a
  # harvested unit's reference to one means nothing upstream, while on the
  # host it would name the host's unit.
  hostOnlyUnits =
    let
      enabledNames = units: lib.attrNames (lib.filterAttrs (_: u: u.enable) units);
    in
    removeAttrs (lib.genAttrs (enabledNames hostConfig.systemd.units) (_: true)) (
      enabledNames config.eval.config.systemd.units
    );
}
