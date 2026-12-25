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
