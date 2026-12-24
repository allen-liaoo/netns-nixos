# systemd.sockets.<name>.networkNamespace = <declared namespace>: socket
# activation inside a namespace.
#
# With socket activation, systemd (PID 1) creates and listens on the socket
# itself, and starts the service only when a connection arrives, handing it
# the listening socket. A socket stays in the network namespace it was
# created in. PID 1 is in the host's namespace, so a socket unit's sockets are
# on the host unless the socket unit has NetworkNamespacePath= itself. Setting
# networkNamespace on the service alone isn't enough: the service would run
# in the namespace but accept connections that arrive on the host.
#
# So this sets NetworkNamespacePath= on the socket unit, and binds it to the
# namespace and its firewall, like a service with networkNamespace
# (consumers.nix). The service the socket activates must be attached to the
# same namespace. Otherwise it would accept connections in the namespace but
# make its own outgoing connections, DNS lookups included, from the host.
{ config, lib, ... }:
let
  inherit (lib) mkOption types;
  namespaces = import ./lib/namespaces.nix { inherit lib; };
  inherit (namespaces) anchor upTarget;

  enabled = namespaces.enabledNamespaces config.networking.namespaces;

  unitsLib = import ./lib/units.nix { inherit lib; };
  nsUnits = lib.mapAttrs (
    n: _:
    unitsLib {
      hostConfig = config;
      nsName = n;
    }
  ) enabled;

  # Dependencies of a socket unit in namespace n.
  #
  # A service with networkNamespace is ordered after the namespace is online
  # (netns-<n>-online.target), so its addresses exist. A socket can't be:
  #   - socket units start early, before sockets.target, which comes before
  #     basic.target;
  #   - some harvested units keep systemd's default dependencies
  #     (network-addresses-<if>, dhcpcd, wireguard-<if>), which order them
  #     after basic.target, and the online target is after them;
  #   - so "socket after online target" would mean the socket is both before
  #     and after basic.target: an ordering cycle, which systemd breaks by
  #     dropping a unit from the boot.
  # The socket waits only for the namespace to exist (netns@<n>) and for its
  # firewall target. None of these wait for basic.target, so they start early.
  #
  # The namespace's addresses aren't configured yet at that point. A socket
  # that listens on a port alone ("8080") binds fine. One on a specific
  # address ("10.250.0.2:8080") fails to bind, unless it sets FreeBind=.
  #
  # wants: the whole namespace (netns-<n>.target), so starting the socket
  # alone also brings up its interfaces and addresses. That's without
  # ordering, so it doesn't make a cycle.
  socketConsumer =
    n:
    let
      firewall = nsUnits.${n}.requiredFirewall;
    in
    {
      bindsTo = [ (anchor n) ] ++ firewall;
      wants = [ (upTarget n) ];
      after = [ (anchor n) ] ++ firewall;
      socketConfig.NetworkNamespacePath = namespaces.nsPath n;
    };

  # The service socket unit s activates, as its systemd.services attribute
  # name, following systemd.socket(5):
  #   - Service=foo.service names it explicitly: "foo";
  #   - with Accept=yes, systemd starts one instance of the template
  #     s@.service per connection, configured as systemd.services."s@";
  #   - otherwise it's the service with the socket's own name: "s".
  # Accept= may be written as a Nix bool or as any of systemd's true strings.
  activatedService =
    s: sock:
    let
      sc = sock.socketConfig;
    in
    if sc ? Service then
      lib.removeSuffix ".service" sc.Service
    else if
      lib.elem (sc.Accept or false) [
        true
        "yes"
        "true"
        "on"
        "1"
      ]
    then
      "${s}@"
    else
      s;

  attached = lib.filterAttrs (_: sock: sock.networkNamespace != null) config.systemd.sockets;
in
{
  options.systemd.sockets = mkOption {
    type = types.attrsOf (
      types.submodule (
        { config, ... }:
        {
          options.networkNamespace = mkOption {
            type = types.nullOr types.str;
            default = null;
            example = "vpn";
            description = ''
              Name of a namespace declared in `networking.namespaces` to create this socket
              unit's sockets in. A name that isn't an enabled namespace fails evaluation, so
              the socket can't end up listening on the host.

              With socket activation, systemd creates the listening socket itself, in the
              host's namespace, and hands it to the service when a connection arrives. So
              attaching only the service isn't enough: it would run in the namespace, but
              accept connections that arrive on the host. The other way round, the service
              the socket activates must have the same `networkNamespace`, or evaluation
              fails: it would accept connections in the namespace, but make its own, DNS
              lookups included, from the host.

              The socket is bound to the namespace and, with `requireFirewall`, its firewall,
              and pulls in the rest of the namespace. It's ordered after those two only, not
              after the namespace is online. A socket unit is ordered before
              `sockets.target`, so before `basic.target`, while the units that set the
              namespace's addresses are ordered after `basic.target`. Ordering the socket
              after them would make a cycle, which systemd breaks at boot by dropping one of
              the jobs. The units that create the namespace and load its firewall have no
              default dependencies, so they can start that early.

              The namespace has no addresses yet when the socket starts. A socket that
              listens on a port alone (`"8080"`) binds fine. One on a specific address
              (`"10.250.0.2:8080"`) needs `socketConfig.FreeBind = true`.
            '';
          };
          # Only for an enabled namespace. For any other name, the assertions
          # below fail evaluation.
          config = lib.mkIf (config.networkNamespace != null && enabled ? ${config.networkNamespace}) (
            socketConsumer config.networkNamespace
          );
        }
      )
    );
  };

  config.assertions = lib.concatLists (
    lib.mapAttrsToList (
      s: sock:
      let
        n = sock.networkNamespace;
        svc = activatedService s sock;
        svcNs = config.systemd.services.${svc}.networkNamespace or null;
      in
      [
        # A mistyped or disabled namespace: the socket gets no config above,
        # so without this it would silently listen on the host.
        {
          assertion = enabled ? ${n};
          message = "systemd.sockets.${s}.networkNamespace: \"${n}\" isn't an enabled namespace in networking.namespaces.";
        }
        # The activated service must be in the same namespace (see the top of
        # the file). A service defined outside NixOS, for example by a package,
        # has no systemd.services entry, so it counts as not attached. The
        # message says which line attaches it. Skipped when the namespace
        # itself is wrong, which the assertion above already reports.
        {
          assertion = !(enabled ? ${n}) || svcNs == n;
          message = "systemd.sockets.${s}.networkNamespace: its service ${svc}.service ${
            if svcNs == null then "isn't attached" else "is attached to \"${svcNs}\""
          }. Set systemd.services.\"${svc}\".networkNamespace = \"${n}\".";
        }
      ]
    ) attached
  );
}
