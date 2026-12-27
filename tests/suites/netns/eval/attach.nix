# Attached services, sockets and containers.
{ lib, h }:
[
  # att: requireFirewall (the default), with an attached service (torrent), a
  # socket-activated service (echo) and a NixOS container (ct).
  # loose: no requireFirewall, with an attached service (probe).
  {
    module = {
      networking.namespaces.att = { };
      networking.namespaces.loose.requireFirewall = false;

      systemd.services.torrent = {
        script = "sleep infinity";
        networkNamespace = "att";
      };
      systemd.services.probe = {
        script = "sleep infinity";
        networkNamespace = "loose";
      };
      systemd.sockets.echo = {
        listenStreams = [ "8080" ];
        socketConfig.Accept = true;
        networkNamespace = "att";
      };
      systemd.services."echo@" = {
        script = "cat";
        serviceConfig.StandardInput = "socket";
        networkNamespace = "att";
      };
      containers.ct = {
        networkNamespaceName = "att";
        autoStart = true;
        config = {
          system.stateVersion = "26.11";
          networking.firewall.enable = false;
        };
      };
      # Upstream's container@ units check their scripts with ShellCheck, which
      # needs GHC, and nixpkgs can't bootstrap GHC on some systems (armv6l,
      # armv7l, powerpc64le). Upstream's own warnings read every service's
      # serviceConfig, which forces those scripts, so without this the host's
      # warnings wouldn't evaluate there.
      systemd.services."container@".enableStrictShellChecks = lib.mkForce false;
      systemd.services."container@ct".enableStrictShellChecks = lib.mkForce false;
    };

    tests =
      { cfg, ... }:
      {
        # With requireFirewall (the default), an attached service doesn't start
        # without its namespace's firewall and stops with it: BindsTo= plus a
        # direct After= on the namespace's firewall target, which is active
        # while the firewall is. Without, it only pulls the namespace in.
        testRequireFirewall =
          let
            deps = u: fw: {
              bound = lib.elem fw cfg.systemd.services.${u}.bindsTo;
              ordered = lib.elem fw cfg.systemd.services.${u}.after;
            };
          in
          {
            expr = {
              torrent = deps "torrent" "netns-att-firewall.target";
              probe = deps "probe" "netns-loose-firewall.target";
            };
            expected = {
              torrent = {
                bound = true;
                ordered = true;
              };
              probe = {
                bound = false;
                ordered = false;
              };
            };
          };

        # networkNamespaceName sets upstream's networkNamespace path and
        # attaches container@ct like any service in att. The path alone
        # wouldn't wait for the namespace, stop with it, or use its DNS.
        testContainerIsAttached =
          let
            unit = cfg.systemd.services."container@ct";
          in
          {
            expr = {
              path = cfg.containers.ct.networkNamespace;
              bound = lib.all (u: lib.elem u unit.bindsTo) [
                "netns@att.service"
                "netns-att-firewall.target"
              ];
              online = lib.elem "netns-att-online.target" unit.after;
              inherit (unit.serviceConfig) NetworkNamespacePath;
            };
            expected = {
              path = "/run/netns/att";
              bound = true;
              online = true;
              NetworkNamespacePath = "/run/netns/att";
            };
          };

        # A socket in att is bound there, and to the namespace and its
        # firewall. Unlike a service, it isn't ordered after the online
        # target: sockets start before basic.target, and some harvested units
        # come after it.
        testSocketIsAttached =
          let
            unit = cfg.systemd.sockets.echo;
          in
          {
            expr = {
              inherit (unit.socketConfig) NetworkNamespacePath;
              bound = lib.all (u: lib.elem u unit.bindsTo) [
                "netns@att.service"
                "netns-att-firewall.target"
              ];
              afterOnline = lib.elem "netns-att-online.target" unit.after;
            };
            expected = {
              NetworkNamespacePath = "/run/netns/att";
              bound = true;
              afterOnline = false;
            };
          };
      };
  }

  # dev: a moved NIC (eth5) and a veth end (ve-dev), with attached services
  # that depend on their devices (supplicant), on a host-only interface's
  # device (hostdev), and on no device (plain).
  {
    module =
      let
        device = i: "sys-subsystem-net-devices-${i}.device";
      in
      {
        networking.namespaces.dev.interfaces = [ "eth5" ];
        networking.veths.dev = {
          dev.interface = "ve-dev";
          _host.interface = "ve-dev-host";
        };
        systemd.services.supplicant = {
          script = "sleep infinity";
          networkNamespace = "dev";
          requires = [ (device "eth5") ];
          after = [ (device "eth5") ];
          # systemd escapes "-" in a device unit's name, as upstream's units do.
          bindsTo = [ (device "ve\\x2ddev") ];
        };
        systemd.services.hostdev = {
          script = "sleep infinity";
          networkNamespace = "dev";
          requires = [ (device "eth0") ];
        };
        systemd.services.plain = {
          script = "sleep infinity";
          networkNamespace = "dev";
        };
      };

    tests =
      { cfg, ... }:
      {
        # An attached service runs in the namespace, where eth5 and ve-dev are
        # created or moved in by their units. Root's device units for them never
        # appear, so a dependency on them would wait for the device timeout and
        # fail. The rest of each directive (the namespace's own ordering) stays.
        testOwnedDevicesBecomeCreatorUnits =
          let
            unit = cfg.systemd.services.supplicant;
          in
          {
            expr = {
              requires = h.directive unit "Requires";
              bindsTo = h.directive unit "BindsTo";
              after = h.directive unit "After";
            };
            expected = {
              requires = [ "netns-dev-move-eth5.service" ];
              bindsTo = lib.sort lib.lessThan [
                "netns-dev-firewall.target"
                "netns@dev.service"
                "veth-dev.service"
              ];
              after = lib.sort lib.lessThan [
                "netns-dev-firewall.target"
                "netns-dev-move-eth5.service"
                "netns-dev-online.target"
                "netns@dev.service"
              ];
            };
          };

        # eth0 isn't the namespace's, so its device unit keeps its host
        # meaning, as other host names in an attached service do.
        testHostDeviceKeepsItsName = {
          expr = h.directive cfg.systemd.services.hostdev "Requires";
          expected = [ "sys-subsystem-net-devices-eth0.device" ];
        };

        # A service that names no device of the namespace gets no unitConfig
        # keys from the translation, so its unit file doesn't change.
        testServiceWithoutDevicesIsUnchanged = {
          expr = h.directive cfg.systemd.services.plain "Requires";
          expected = [ ];
        };
      };
  }

  # Bad host: services attached to a namespace that isn't declared (nope) or
  # is disabled (off).
  {
    badModule = {
      networking.namespaces.off.enable = false;
      systemd.services.typo = {
        script = "true";
        networkNamespace = "nope";
      };
      systemd.services.disabled = {
        script = "true";
        networkNamespace = "off";
      };
    };

    tests =
      { bad, ... }:
      {
        # A service attached to a namespace that isn't declared, or is
        # disabled, would otherwise run on the host, unconfined. The container
        # lost (below) isn't reported a second time as container@lost.
        testUnenabledNetworkNamespaceIsRejected = {
          expr = h.failedWith "systemd.services." bad;
          expected = lib.sort lib.lessThan [
            "systemd.services.typo.networkNamespace: \"nope\" isn't an enabled namespace in networking.namespaces."
            "systemd.services.disabled.networkNamespace: \"off\" isn't an enabled namespace in networking.namespaces."
          ];
        };
      };
  }

  # Bad host: sockets in att whose service isn't attached, by the socket's
  # name (leaky.service) and by Service= (other.service). acc's template
  # service (Accept=) is attached.
  {
    badModule = {
      networking.namespaces.att = { };
      systemd.sockets.leaky = {
        listenStreams = [ "9001" ];
        networkNamespace = "att";
      };
      systemd.services.leaky.script = "true";
      systemd.sockets.named = {
        listenStreams = [ "9002" ];
        socketConfig.Service = "other.service";
        networkNamespace = "att";
      };
      systemd.services.other.script = "true";
      systemd.sockets.acc = {
        listenStreams = [ "9003" ];
        socketConfig.Accept = true;
        networkNamespace = "att";
      };
      systemd.services."acc@" = {
        script = "true";
        networkNamespace = "att";
      };
    };

    tests =
      { bad, ... }:
      {
        # The service a socket activates must be in the same namespace, or it
        # would make its own connections from the host. Found through the
        # socket's name, Service=, or the template for Accept=.
        testSocketServiceMustBeAttached = {
          expr = h.failedWith "systemd.sockets." bad;
          expected = lib.sort lib.lessThan [
            "systemd.sockets.leaky.networkNamespace: its service leaky.service isn't attached. Set systemd.services.\"leaky\".networkNamespace = \"att\"."
            "systemd.sockets.named.networkNamespace: its service other.service isn't attached. Set systemd.services.\"other\".networkNamespace = \"att\"."
          ];
        };
      };
  }

  # Bad host: a container attached to a namespace that isn't declared.
  {
    badModule.containers.lost = {
      networkNamespaceName = "nope";
      config.system.stateVersion = "26.11";
    };

    tests =
      { bad, ... }:
      {
        # A name that isn't a declared namespace would leave the container
        # with a path nothing creates.
        testUndeclaredContainerNamespaceIsRejected = {
          expr = h.failedWith "containers." bad;
          expected = [
            "containers.lost.networkNamespaceName: \"nope\" isn't an enabled namespace in networking.namespaces."
          ];
        };
      };
  }
]
