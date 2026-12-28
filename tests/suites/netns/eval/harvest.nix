# Harvesting: which upstream units are redefined in a namespace.
{ lib, h }:
let
  m = h.messages;
in
[
  # vpn: a bit of every networking module that gets harvested, a veth, and one
  # service that isn't networking (foo).
  {
    module = {
      networking.veths.vpn = {
        vpn.interface = "ve-vpn";
        _host.interface = "ve-vpn-host";
      };
      networking.namespaces.vpn = {
        config = {
          networking.interfaces.ve-vpn.ipv4.addresses = [
            {
              address = "10.250.0.2";
              prefixLength = 30;
            }
          ];
          networking.defaultGateway = {
            address = "10.250.0.1";
            interface = "ve-vpn";
          };
          networking.firewall.allowedTCPPorts = [ 8080 ];
          networking.nat = {
            enable = true;
            internalInterfaces = [ "ve-lab" ];
            externalInterface = "wg0";
          };
          networking.fooOverUDP.fou0 = {
            port = 9001;
            protocol = 4;
          };
          networking.wireguard.interfaces.wg0 = {
            ips = [ "10.64.0.2/32" ];
            privateKeyFile = "/run/keys/wg0";
            # Each peer gets a unit of its own, which is harvested too.
            peers = [
              {
                name = "p0";
                publicKey = "IujkG119YPr2cVQzJkSLYCdjpHIDjvr/qH1w1tdKswY=";
                allowedIPs = [ "10.64.0.1/32" ];
              }
            ];
          };
          networking.ucarp = {
            enable = true;
            interface = "ve-vpn";
            srcIp = "10.250.0.2";
            vhId = 1;
            passwordFile = "/run/keys/ucarp";
            addr = "10.250.0.3";
            upscript = h.pkgs.writeScript "ucarp-up" "";
            downscript = h.pkgs.writeScript "ucarp-down" "";
          };
          networking.nameservers = [ "10.64.0.1" ];
          systemd.services.foo = {
            script = "true";
            wantedBy = [ "multi-user.target" ];
          };
        };
      };
      networking.interfaces.ve-vpn-host.ipv4.addresses = [
        {
          address = "10.250.0.1";
          prefixLength = 30;
        }
      ];
    };

    tests =
      { cfg, ... }:
      let
        harvested = lib.attrNames cfg.networking.namespaces.vpn.harvested;
      in
      {
        # Only units from upstream's networking modules are redefined in a
        # namespace. A missing one silently doesn't run there; an extra one
        # runs where it doesn't belong.
        testHarvestsVpnsNetworkingServices = {
          expr = harvested;
          expected = [
            "fou0-fou-encap"
            "network-addresses-ve-vpn"
            "nftables"
            "ucarp"
            "wireguard-wg0"
            "wireguard-wg0-peer-p0"
          ];
        };

        # A service that isn't networking (foo) would lose the rest of its
        # config in the namespace, so it isn't moved; the user is told to
        # attach it with networkNamespace instead.
        testWarnsAboutNonNetworkingService = {
          expr = {
            moved = lib.elem "foo" harvested;
            warned = lib.any (lib.hasInfix "foo.service") cfg.warnings;
          };
          expected = {
            moved = false;
            warned = true;
          };
        };
      };
  }

  # j64: Jool, a harvested networking module whose kernel module is out of
  # tree and whose tool isn't on the host.
  {
    module = {
      networking.namespaces.j64.config.networking.jool = {
        enable = true;
        siit.default.global.pool6 = "fd::/96";
        nat64.default = { };
      };
    };

    tests =
      { cfg, ... }:
      {
        # A Jool instance belongs to the network namespace that adds it, so
        # each instance's unit is redefined in the namespace. (The namespace's
        # firewall, nftables, is harvested too.)
        testHarvestsJoolInstances = {
          expr = lib.filter (lib.hasPrefix "jool") (lib.attrNames cfg.networking.namespaces.j64.harvested);
          expected = [
            "jool-nat64-default"
            "jool-siit-default"
          ];
        };

        # The host's kernel runs every namespace, and the jool module only adds
        # its kernel module package and tool in the namespace's config, so the
        # host is told about both. Without the package, the instances can't be
        # added: unsupported until the user adds it.
        testJoolHostNeeds = {
          expr = {
            unsupported = lib.filter (lib.hasInfix "kernel module package") cfg.networking.namespaces.j64.unsupported;
            tools = lib.elem (h.inNamespace "j64" (m.advisory.missingHostTools { tools = [ "jool-cli" ]; })) cfg.warnings;
          };
          expected = {
            unsupported = [
              (h.inNamespace "j64" (m.unsupported.missingHostKernelModulePackage { package = "jool"; }))
            ];
            tools = true;
          };
        };
      };
  }

  # xh: a networking service of the user's own (xh-route), harvested because
  # extraHarvest matches it.
  {
    module = {
      networking.namespaces.xh = {
        extraHarvest = [ "xh-.*" ];
        config.systemd.services.xh-route = {
          script = "true";
          wantedBy = [ "multi-user.target" ];
        };
      };
    };

    tests =
      { cfg, ... }:
      {
        # The warning about a service that doesn't run in the namespace
        # suggests extraHarvest for a networking service of the user's own.
        # A matching service is redefined on the host and runs in the
        # namespace, and the warning goes away.
        testExtraHarvest = {
          expr = {
            harvested = cfg.networking.namespaces.xh.harvested ? xh-route;
            inherit (cfg.systemd.services.netns-xh-xh-route.serviceConfig) NetworkNamespacePath;
            warned = lib.any (lib.hasInfix "xh-route.service") cfg.warnings;
          };
          expected = {
            harvested = true;
            NetworkNamespacePath = "/run/netns/xh";
            warned = false;
          };
        };
      };
  }

  # ud: directives that name units, set through unitConfig, on an upstream
  # unit (nftables) and on a service of the user's own (ud-helper).
  {
    module = {
      networking.namespaces.ud = {
        extraHarvest = [ "ud-.*" ];
        config.systemd.services = {
          nftables.unitConfig = {
            Wants = [ "ud-helper.service" ];
            PropagatesReloadTo = "ud-helper.service";
          };
          ud-helper = {
            script = "true";
            unitConfig.Description = "Set through unitConfig";
            serviceConfig.Slice = "system.slice";
          };
        };
      };
    };

    tests =
      { cfg, ... }:
      {
        # A directive that names units is renamed whether it was set through a
        # NixOS option (wants) or through unitConfig directly, and whether or
        # not NixOS has an option for it (PropagatesReloadTo). A name that
        # isn't harvested (a slice) keeps its host meaning. Description= set
        # only through unitConfig is kept.
        testDirectivesNamingUnits =
          let
            nftables = cfg.systemd.services.netns-ud-nftables;
            helper = cfg.systemd.services.netns-ud-ud-helper;
          in
          {
            expr = {
              wants = lib.elem "netns-ud-ud-helper.service" (h.directive nftables "Wants");
              propagatesReloadTo = h.directive nftables "PropagatesReloadTo";
              slice = helper.serviceConfig.Slice;
              inherit (helper.unitConfig) Description;
            };
            expected = {
              wants = true;
              propagatesReloadTo = [ "netns-ud-ud-helper.service" ];
              slice = [ "system.slice" ];
              Description = "Set through unitConfig";
            };
          };
      };
  }

  # ala, alb: the same alias on a service of the user's own in two
  # namespaces, a reference to it, a service bound to it (al-built), and an
  # alias on a harvested upstream target.
  {
    module = {
      networking.namespaces.ala = {
        extraHarvest = [ "al-.*" ];
        config.systemd = {
          services.al-helper = {
            script = "true";
            aliases = [ "al-alias.service" ];
          };
          services.al-user = {
            script = "true";
            wants = [ "al-alias.service" ];
            wantedBy = [ "multi-user.target" ];
          };
          services.al-built = {
            script = "true";
            bindsTo = [ "al-alias.service" ];
            wantedBy = [ "al-helper.service" ];
          };
          targets.networking-scripted.aliases = [ "al-net.target" ];
        };
      };
      networking.namespaces.alb = {
        extraHarvest = [ "al-.*" ];
        config.systemd.services.al-helper = {
          script = "true";
          aliases = [ "al-alias.service" ];
        };
      };
    };

    tests =
      { cfg, ... }:
      {
        # An alias is another name of the namespace's unit, so it gets the
        # namespace's prefix, like the unit's own name. Unprefixed, two
        # namespaces would claim one name (NixOS keeps the last silently), and
        # the host's references to it would reach into a namespace. A
        # reference to the alias follows it into the namespace. An alias is
        # the same unit, so a unit bound to the alias and wanted by the unit's
        # own name (al-built) is built on it, like a VLAN on its bridge: the
        # namespace's network target wants it too.
        testAliasesBelongToTheNamespace = {
          expr = {
            ala = cfg.systemd.services.netns-ala-al-helper.aliases;
            alb = cfg.systemd.services.netns-alb-al-helper.aliases;
            target = cfg.systemd.targets.netns-ala-networking-scripted.aliases;
            wants = lib.elem "netns-ala-al-alias.service" (h.directive cfg.systemd.services.netns-ala-al-user "Wants");
            builtOn = lib.elem "netns-ala-network.target" cfg.systemd.services.netns-ala-al-built.wantedBy;
          };
          expected = {
            ala = [ "netns-ala-al-alias.service" ];
            alb = [ "netns-alb-al-alias.service" ];
            target = [ "netns-ala-al-net.target" ];
            wants = true;
            builtOn = true;
          };
        };
      };
  }

  # tp: a template of the user's own (tp-tpl@) with an alias (tp-alt@),
  # harvested because extraHarvest matches it, an instance defined as a
  # drop-in (tp-tpl@one), which extraHarvest doesn't match, and references to
  # instances that aren't defined, by the template's name (tp-tpl@two) and by
  # its alias (tp-alt@three).
  {
    module = {
      networking.namespaces.tp = {
        extraHarvest = [
          "tp-tpl@"
          "tp-user"
        ];
        config.systemd.services = {
          "tp-tpl@" = {
            script = "true";
            aliases = [ "tp-alt@.service" ];
          };
          "tp-tpl@one" = {
            overrideStrategy = "asDropin";
            wantedBy = [ "multi-user.target" ];
          };
          tp-user = {
            script = "true";
            wants = [
              "tp-tpl@two.service"
              "tp-alt@three.service"
            ];
            wantedBy = [ "multi-user.target" ];
          };
        };
      };
    };

    tests =
      { cfg, ... }:
      {
        # An instance belongs with its template. A defined instance is
        # harvested with it, and stays a drop-in, so it extends the renamed
        # template instead of replacing it. A reference to an instance that
        # isn't defined is renamed too, so systemd loads it from the renamed
        # template. systemd loads an instance of the template's alias from the
        # template as well, so that's renamed the same way.
        testInstancesFollowTheirTemplate = {
          expr = {
            harvested = cfg.networking.namespaces.tp.harvested ? "tp-tpl@one";
            inherit (cfg.systemd.services."netns-tp-tp-tpl@one") overrideStrategy;
            wants = lib.elem "netns-tp-tp-tpl@two.service" (h.directive cfg.systemd.services.netns-tp-tp-user "Wants");
            aliasWants = lib.elem "netns-tp-tp-alt@three.service" (h.directive cfg.systemd.services.netns-tp-tp-user "Wants");
            warned = lib.any (lib.hasInfix "tp-tpl@one.service") cfg.warnings;
          };
          expected = {
            harvested = true;
            overrideStrategy = "asDropin";
            wants = true;
            aliasWants = true;
            warned = false;
          };
        };
      };
  }

  # Drop-ins of the user's own.
  # dp: a service that NixOS makes a drop-in, because a package ships a unit
  # file of that name. Only building its units shows that, so the eval check
  # builds its drop-in check (default.nix).
  # dd (bad host): a service with overrideStrategy = "asDropin".
  {
    module = {
      networking.namespaces.dp = {
        extraHarvest = [ "dp-.*" ];
        config.systemd = {
          packages = [
            (h.pkgs.writeTextDir "lib/systemd/system/dp-pkg.service" ''
              [Service]
              ExecStart=/run/current-system/sw/bin/true
            '')
          ];
          services.dp-pkg.wantedBy = [ "multi-user.target" ];
        };
      };
    };

    badModule.networking.namespaces.dd = {
      extraHarvest = [ "dd-.*" ];
      config.systemd.services.dd-dropin = {
        overrideStrategy = "asDropin";
        wantedBy = [ "multi-user.target" ];
      };
    };

    tests =
      { bad, ... }:
      {
        # A drop-in only extends a unit file of the same name, and the
        # namespace's copy is renamed, so it would extend nothing. NixOS always
        # makes a unit with overrideStrategy = "asDropin" a drop-in, so that
        # fails evaluation. (dp's drop-in is only known when its units are
        # built: the eval check builds its check, default.nix.)
        testDropInsWithoutBaseFail = {
          expr = lib.filter (lib.hasInfix "dd-dropin.service can't run in the namespace") (
            h.failedWith "networking.namespaces.dd." bad
          );
          expected = [
            "networking.namespaces.dd.config: dd-dropin.service can't run in the namespace, because it's a drop-in that would extend nothing there. A drop-in only extends a unit file of the same name that systemd or a package ships, and the namespace's copy is renamed to netns-dd-dd-dropin.service. Run the service on the host with systemd.services.<name>.networkNamespace = \"dd\" instead."
          ];
        };
      };
  }

  # hs: units started by host units: the iptables firewall (wanted by
  # sysinit.target), and services of the user's own wanted (hs-follower) and
  # required (hs-required) by a host service. One more is upheld by a
  # harvested service (hs-upheld).
  # dh: DHCP on a veth end, so dhcpcd is harvested.
  {
    module = {
      networking.namespaces.hs = {
        extraHarvest = [ "hs-.*" ];
        config = {
          networking.nftables.enable = false;
          systemd.services.hs-follower = {
            script = "true";
            wantedBy = [ "hs-host.service" ];
          };
          systemd.services.hs-required = {
            script = "true";
            requiredBy = [ "hs-host.service" ];
          };
          systemd.services.hs-upheld = {
            script = "true";
            upheldBy = [ "hs-follower.service" ];
          };
        };
      };
      networking.veths.dh = {
        dh.interface = "ve-dh";
        _host.interface = "ve-dh-host";
      };
      networking.namespaces.dh.config.networking = {
        interfaces.ve-dh.useDHCP = true;
        # The hostname warning is warnings.nix's to test.
        dhcpcd.setHostname = false;
      };
    };

    tests =
      { cfg, ... }:
      {
        # Only the namespace starts its units: a host unit that started one
        # would also bring up the namespace. Upstream has the host's
        # sysinit.target want the iptables firewall, to start it as the system
        # comes up; in the namespace, that's the namespace's up target. A
        # service wanted or required by a host service has no counterpart, so
        # it starts with the namespace too, with a warning. requiredBy and
        # upheldBy pull a unit in like wantedBy, so a harvested unit in them
        # is renamed (hs-upheld), like in wantedBy.
        testOnlyTheNamespaceStartsItsUnits = {
          expr = {
            firewall = cfg.systemd.services.netns-hs-firewall.wantedBy;
            follower = cfg.systemd.services.netns-hs-hs-follower.wantedBy;
            required = cfg.systemd.services.netns-hs-hs-required.requiredBy;
            upheld = cfg.systemd.services.netns-hs-hs-upheld.upheldBy;
            warnings = lib.filter (lib.hasPrefix "networking.namespaces.hs.config: hs-") cfg.warnings;
          };
          expected = {
            firewall = [ "netns-hs.target" ];
            follower = [ "netns-hs.target" ];
            required = [ "netns-hs.target" ];
            upheld = [ "netns-hs-hs-follower.service" ];
            warnings = [
              "networking.namespaces.hs.config: hs-follower.service is wanted by hs-host.service, a host unit, but a host unit can't start the namespace's units. Starting one would also bring up the namespace, so netns-hs.target starts hs-follower.service instead, whenever the namespace comes up. To start it with hs-host.service, run it on the host with systemd.services.<name>.networkNamespace = \"hs\"."
              "networking.namespaces.hs.config: hs-required.service is required by hs-host.service, a host unit, but a host unit can't start the namespace's units. Starting one would also bring up the namespace, so netns-hs.target starts hs-required.service instead, whenever the namespace comes up. To start it with hs-host.service, run it on the host with systemd.services.<name>.networkNamespace = \"hs\"."
            ];
          };
        };

        # A name in a harvested unit means the unit in upstream's system. The
        # namespace turns resolvconf off, so upstream's dhcpcd wants and is
        # ordered after a unit that doesn't exist there, which does nothing.
        # On the host it would start the host's resolvconf, so it's dropped.
        # A unit both systems have (systemd-modules-load) or that comes from
        # systemd itself (sysinit.target) is the same unit on the host, so it's
        # kept.
        testReferencesMeanUpstreamsUnits =
          let
            dhcpcd = cfg.systemd.services.netns-dh-dhcpcd;
          in
          {
            expr = {
              dhcpcd = lib.any (lib.hasPrefix "resolvconf") (h.directive dhcpcd "Wants" ++ h.directive dhcpcd "After");
              nftables = lib.elem "sysinit.target" (h.directive cfg.systemd.services.netns-dh-nftables "After");
              firewall = lib.elem "systemd-modules-load.service" (h.directive cfg.systemd.services.netns-hs-firewall "After");
            };
            expected = {
              dhcpcd = false;
              nftables = true;
              firewall = true;
            };
          };

        # The nested evaluation isn't a container, so upstream's dhcpcd module
        # picks its udev build, which waits for udev to report each interface.
        # udev never sees a namespace's interfaces, so the namespace's dhcpcd
        # runs the build upstream uses in containers.
        testDhcpcdIsBuiltWithoutUdev = {
          expr = lib.hasPrefix "@${h.pkgs.dhcpcd.override { withUdev = false; }}/" cfg.systemd.services.netns-dh-dhcpcd.serviceConfig.ExecStart;
          expected = true;
        };
      };
  }

  # sc: services of the user's own whose scripts name units: a harvested one
  # (sc-helper), its alias (sc-alias), an instance of a harvested template
  # (sc-tpl@x), and one that stays the host's (libvirtd).
  {
    module = {
      networking.namespaces.sc = {
        extraHarvest = [ "sc-.*" ];
        config.systemd.services = {
          sc-helper = {
            script = "true";
            aliases = [ "sc-alias.service" ];
          };
          "sc-tpl@".script = "true";
          sc-names.script = "systemctl start sc-alias.service sc-tpl@x.service network-online.target";
          sc-user = {
            script = "systemctl restart sc-helper.service";
            serviceConfig.ExecStartPost = "systemctl reload 'sc-helper.service'";
          };
          sc-host.script = "systemctl is-active libvirtd.service";
        };
      };
    };

    tests =
      { cfg, ... }:
      {
        # A script reaches units by name when it runs, so a script naming a
        # renamed unit reaches the host's unit of that name, or none. That
        # warns, once per name. Every name of the namespace's units is renamed,
        # so an alias (sc-alias) or an instance of a harvested template
        # (sc-tpl@x) warns too, and so does a root target the namespace has its
        # own copy of (network-online.target), which would reach the host's.
        # A name that isn't renamed (libvirtd) means the host's unit, as
        # upstream meant, so it doesn't.
        testScriptsNamingRenamedUnitsWarn = {
          expr = lib.filter (lib.hasPrefix "networking.namespaces.sc.config: the scripts") cfg.warnings;
          expected = [
            "networking.namespaces.sc.config: the scripts of sc-names.service refer to sc-alias.service, so they can't reach the namespace's sc-alias.service. A script finds a unit by its name when the script runs (for example, with systemctl), and the namespace's unit is named netns-sc-sc-alias.service on the host. To reach it, use that name in the script."
            "networking.namespaces.sc.config: the scripts of sc-names.service refer to sc-tpl@x.service, so they can't reach the namespace's sc-tpl@x.service. A script finds a unit by its name when the script runs (for example, with systemctl), and the namespace's unit is named netns-sc-sc-tpl@x.service on the host. To reach it, use that name in the script."
            "networking.namespaces.sc.config: the scripts of sc-names.service refer to network-online.target, so they can't reach the namespace's network-online.target. A script finds a unit by its name when the script runs (for example, with systemctl), and the namespace's unit is named netns-sc-online.target on the host. To reach it, use that name in the script."
            "networking.namespaces.sc.config: the scripts of sc-user.service refer to sc-helper.service, so they can't reach the namespace's sc-helper.service. A script finds a unit by its name when the script runs (for example, with systemctl), and the namespace's unit is named netns-sc-sc-helper.service on the host. To reach it, use that name in the script."
          ];
        };
      };
  }

  # rq (bad host): units that depend on units only the host has: a service of
  # the user's own that requires resolvconf, which the namespace turns off,
  # one whose Slice= is a slice only the host defines, and upstream's
  # networking-scripted.target, extended to require resolvconf.
  {
    badModule = {
      networking.namespaces.rq = {
        extraHarvest = [ "rq-.*" ];
        config.systemd = {
          services.rq-user = {
            script = "true";
            requires = [ "resolvconf.service" ];
          };
          services.rq-sliced = {
            script = "true";
            serviceConfig.Slice = "rq-host.slice";
          };
          targets.networking-scripted.requires = [ "resolvconf.service" ];
        };
      };
      systemd.slices.rq-host = { };
    };

    tests =
      { bad, ... }:
      {
        # Requires= on a unit upstream's system doesn't have would make the
        # unit fail there, so dropping it would change what the unit does,
        # and keeping it would tie the unit to the host's. That fails
        # evaluation. The rule is the directive's, wherever it's set: Slice=
        # in a service's [Service] section (rq-sliced), and Requires= on a
        # harvested target.
        testRequiredHostOnlyUnitFails = {
          expr = h.failedWith "networking.namespaces.rq." bad;
          expected = [
            "networking.namespaces.rq.config: networking-scripted.target depends on resolvconf.service through Requires=, but the namespace's config doesn't enable resolvconf.service; only the host's does. Keeping the dependency would tie networking-scripted.target to the host's resolvconf.service, and dropping it would change what networking-scripted.target does, because Requires= doesn't ignore a missing unit. Remove the dependency from networking-scripted.target, or run the service on the host with systemd.services.<name>.networkNamespace = \"rq\"."
            "networking.namespaces.rq.config: rq-sliced.service depends on rq-host.slice through Slice=, but the namespace's config doesn't enable rq-host.slice; only the host's does. Keeping the dependency would tie rq-sliced.service to the host's rq-host.slice, and dropping it would change what rq-sliced.service does, because Slice= doesn't ignore a missing unit. Remove the dependency from rq-sliced.service, or run the service on the host with systemd.services.<name>.networkNamespace = \"rq\"."
            "networking.namespaces.rq.config: rq-user.service depends on resolvconf.service through Requires=, but the namespace's config doesn't enable resolvconf.service; only the host's does. Keeping the dependency would tie rq-user.service to the host's resolvconf.service, and dropping it would change what rq-user.service does, because Requires= doesn't ignore a missing unit. Remove the dependency from rq-user.service, or run the service on the host with systemd.services.<name>.networkNamespace = \"rq\"."
          ];
        };
      };
  }
]
