# Facts about systemd units, and NixOS's options for them, that hold for any
# unit: device units, template instances, and the directives that name
# units. Nothing here depends on a namespace. Plain functions, not a module.
{ lib }:
rec {
  # Interface name -> the name of the device unit systemd gives it when udev
  # reports it, as upstream's units name it.
  netDevice = utils: i: "sys-subsystem-net-devices-${utils.escapeSystemdPath i}.device";

  # sys-subsystem-net-devices-<if>.device is the device unit systemd creates
  # when udev reports interface <if>.
  isNetDevice = u: lib.hasPrefix "sys-subsystem-net-devices-" u && lib.hasSuffix ".device" u;

  # dev-net-tun.device is the device unit of /dev/net/tun, the host device
  # that tun/tap interfaces are created through.
  isTunDevice = u: u == "dev-net-tun.device";

  # The template unit name `u` is an instance of ("foo@bar.service" ->
  # "foo@.service"), or null.
  templateOf =
    u:
    let
      m = builtins.match "([^@]+@).+\\.([^.]+)" u;
    in
    if m == null then null else "${builtins.elemAt m 0}.${builtins.elemAt m 1}";

  # The directives whose value names units (systemd.unit(5),
  # systemd.service(5), systemd.resource-control(5)). NixOS writes its
  # dependency options (after, wants, ...) into these unitConfig keys, so the
  # merged keys hold every unit a directive names, however it was set.
  # Sockets, timers and paths aren't harvested; if they ever are, add their
  # Service= and Unit=.
  unitNameDirectives = [
    "Requires"
    "Wants"
    "Upholds"
    "After"
    "Before"
    "BindsTo"
    "PartOf"
    "Conflicts"
    "Requisite"
    "OnFailure"
    "OnSuccess"
    "PropagatesReloadTo"
    "ReloadPropagatedFrom"
    "PropagatesStopTo"
    "StopPropagatedFrom"
    "JoinsNamespaceOf"
    "Sockets"
    "Slice"
  ];

  # NixOS's list options that name units, each with the unitConfig key NixOS
  # writes it into (unitConfig in nixos/lib/systemd-lib.nix), as
  # { "<option>" = "<directive>"; }.
  dependencyOptionDirectives = {
    requires = "Requires";
    wants = "Wants";
    upholds = "Upholds";
    after = "After";
    before = "Before";
    bindsTo = "BindsTo";
    partOf = "PartOf";
    conflicts = "Conflicts";
    requisite = "Requisite";
    onFailure = "OnFailure";
    onSuccess = "OnSuccess";
  };

  # Input: a unit section (unitConfig or serviceConfig) and a directive name.
  # Output: the unit names the directive holds, as a list.
  directiveUnits = section: key: lib.concatMap asList (lib.toList (section.${key} or [ ]));

  # The directives in unitNameDirectives that do nothing for a unit that
  # doesn't exist: Wants= says so (systemd.unit(5)), Upholds= is a lasting
  # Wants=, and the others only relate to the named unit if it runs. The rest
  # (Requires=, Requisite= and BindsTo= fail; systemd doesn't document
  # Sockets= and Slice=) can't drop a missing unit without changing meaning.
  toleratesMissingUnits = [
    "Wants"
    "Upholds"
    "After"
    "Before"
    "PartOf"
    "Conflicts"
    "OnFailure"
    "OnSuccess"
    "PropagatesReloadTo"
    "ReloadPropagatedFrom"
    "PropagatesStopTo"
    "StopPropagatedFrom"
    "JoinsNamespaceOf"
  ];

  # The options that name the units that pull a unit in: each listed unit
  # wants, requires or upholds it. NixOS turns them into symlinks
  # (<unit>.wants/, ...), not unitConfig keys.
  pulledInByOptions = [
    "wantedBy"
    "requiredBy"
    "upheldBy"
  ];

  # A directive's value as a list: a list as it is, or a string split at
  # spaces.
  asList = x: if builtins.isList x then x else lib.filter (w: w != "") (lib.splitString " " (toString x));

  # Directive `key` of a mapped section (mapDirectives in
  # unit/directives.nix), with this module's own units `added`.
  withAddedUnits = section: key: added: lib.unique ((section.${key} or [ ]) ++ added);
}
