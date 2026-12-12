# Which of the nested evaluation's units are harvested: redefined on the host,
# inside the namespace. Plain functions, not a module.
{ lib }:
rec {
  # Units are harvested by provenance: a unit is redefined on the host if at
  # least one of its definitions comes from one of these upstream module
  # files (relative to nixos/modules, without .nix). New units upstream adds
  # to these files are picked up without changes here. Everything else the
  # nested evaluation generates (journald, getty, ...) is ignored; see
  # `dropped` in namespace.nix for the warning when that loses something.
  harvestFiles = [
    "tasks/network-interfaces(-scripted)?"
    "services/networking/nftables"
    "services/networking/firewall(-iptables|-nftables)?"
    "services/networking/nat(-iptables|-nftables)?"
    "services/networking/wireguard"
    "services/networking/dhcpcd"
  ];

  fromNetworkingModule =
    file:
    lib.any (re: builtins.match ".*/nixos/modules/(${re})\\.nix" (toString file) != null) harvestFiles;

  # Attribute name -> files that define it, for an attrsOf option such as
  # systemd.services. Top-level mkIf/mkMerge are already discharged in
  # definitionsWithLocations, so the definitions of disabled modules don't
  # appear.
  definitionFiles =
    option: lib.zipAttrs (map (d: lib.mapAttrs (_: _: d.file) d.value) option.definitionsWithLocations);

  harvestedOf =
    ns:
    let
      files = definitionFiles ns.eval.options.systemd.services;
    in
    lib.filterAttrs (
      u: svc:
      svc.enable
      && (
        lib.any fromNetworkingModule (files.${u} or [ ])
        || lib.any (re: builtins.match re u != null) ns.extraHarvest
      )
    ) ns.eval.config.systemd.services;

  # Targets the upstream networking modules define, picked like services:
  # wireguard-<name>.target (what pulls in wireguard-<name>.service),
  # networking-scripted.target, and their additions to network.target.
  harvestedTargetsOf =
    ns:
    let
      files = definitionFiles ns.eval.options.systemd.targets;
    in
    lib.filterAttrs (
      u: t: t.enable && lib.any fromNetworkingModule (files.${u} or [ ])
    ) ns.eval.config.systemd.targets;

  # systemd.network.<kind> entries something other than the harvested
  # upstream modules defines.
  userNetworkEntries =
    nested: kind:
    lib.attrNames (
      lib.filterAttrs (_: files: !lib.all fromNetworkingModule files) (
        definitionFiles nested.options.systemd.network.${kind}
      )
    );
}
