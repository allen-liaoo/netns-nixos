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
    "services/networking/ucarp"
    "services/networking/jool"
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

  # The template a unit attribute name is an instance of ("foo@bar" ->
  # "foo@"), or null. Names are without suffix, as in systemd.services.
  templateOf =
    u:
    let
      m = builtins.match "([^@]+@).+" u;
    in
    if m == null then null else builtins.head m;

  # A service is harvested by its own definitions (provenance or
  # extraHarvest), or as an instance of a template that is: an instance
  # belongs wherever its template is.
  harvestedOf =
    ns:
    let
      files = definitionFiles ns.eval.options.systemd.services;
      services = ns.eval.config.systemd.services;
      harvestedByItself =
        u:
        (services.${u}.enable or false)
        && (
          lib.any fromNetworkingModule (files.${u} or [ ])
          || lib.any (re: builtins.match re u != null) ns.extraHarvest
        );
    in
    lib.filterAttrs (
      u: svc: svc.enable && (harvestedByItself u || (templateOf u != null && harvestedByItself (templateOf u)))
    ) services;

  # Targets the upstream networking modules define, picked like services:
  # wireguard-<name>.target (what pulls in wireguard-<name>.service),
  # networking-scripted.target, and their additions to network.target.
  harvestedTargetsOf =
    ns:
    let
      files = definitionFiles ns.eval.options.systemd.targets;
      targets = ns.eval.config.systemd.targets;
      harvestedByItself =
        u: (targets.${u}.enable or false) && lib.any fromNetworkingModule (files.${u} or [ ]);
    in
    lib.filterAttrs (
      u: t: t.enable && (harvestedByItself u || (templateOf u != null && harvestedByItself (templateOf u)))
    ) targets;

  # The items of a list option of the nested evaluation (assertions,
  # warnings) that the host passes on: those defined by the upstream
  # networking modules, or outside nixpkgs' NixOS modules (the user's
  # `config`, this module). The nested evaluation isn't a container
  # (base.nix), so other NixOS modules assert what a whole system needs, such
  # as a root file system and a boot loader; those don't apply to a
  # namespace. Filtering definitions, not merged items, also leaves the
  # conditions of those assertions unevaluated.
  passedOnDefs =
    modulesPath: option:
    lib.concatMap (d: d.value) (
      lib.filter (
        d: fromNetworkingModule d.file || !lib.hasPrefix "${toString modulesPath}/" (toString d.file)
      ) option.definitionsWithLocations
    );

  # The non-empty definitions of `option` that come from the upstream
  # networking modules, as they are.
  networkingDefinitions =
    option:
    lib.filter (v: v != [ ] && v != { }) (
      map (d: d.value) (lib.filter (d: fromNetworkingModule d.file) option.definitionsWithLocations)
    );

  # Host config the namespace's networking needs that the host lacks.
  # Harvesting carries over units only, and this module doesn't change the
  # host's non-networking config, so users provide these themselves:
  #   users, groups: what the harvested services run as (User=, Group=,
  #     SupplementaryGroups=; not DynamicUser=). They fail to start without.
  #   kernelModules: what upstream's networking modules load at boot. Most
  #     load on demand anyway; fou and conntrack helpers don't.
  #   kernelModulePackages: the out-of-tree kernel module packages upstream's
  #     networking modules add (boot.extraModulePackages), by name. Without
  #     one, its modules don't exist on the host's kernel.
  #   tools: what upstream's networking modules put on PATH (dhcpcd, nft,
  #     wg), for running them in the namespace.
  hostGapsOf =
    hostConfig: ns:
    let
      services = lib.filter (s: !(s.serviceConfig.DynamicUser or false)) (lib.attrValues ns.harvested);
      # The users or groups the services name in these serviceConfig keys.
      runAs =
        keys:
        lib.unique (
          lib.concatMap (s: lib.concatMap (k: lib.toList (s.serviceConfig.${k} or [ ])) keys) services
        );
      fromModules = option: lib.unique (lib.concatLists (networkingDefinitions option));
      hostTools = map lib.getName hostConfig.environment.systemPackages;
      hostModulePackages = map lib.getName hostConfig.boot.extraModulePackages;
    in
    {
      users = lib.filter (u: !(hostConfig.users.users ? ${u})) (runAs [ "User" ]);
      groups = lib.filter (g: !(hostConfig.users.groups ? ${g})) (
        runAs [
          "Group"
          "SupplementaryGroups"
        ]
      );
      kernelModules = lib.subtractLists hostConfig.boot.kernelModules (
        fromModules ns.eval.options.boot.kernelModules
      );
      kernelModulePackages = map lib.getName (
        lib.filter (p: !(lib.elem (lib.getName p) hostModulePackages)) (
          fromModules ns.eval.options.boot.extraModulePackages
        )
      );
      tools = map lib.getName (
        lib.filter (p: !(lib.elem (lib.getName p) hostTools)) (
          fromModules ns.eval.options.environment.systemPackages
        )
      );
    };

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
