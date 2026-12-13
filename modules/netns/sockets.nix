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
  units = import ./lib/units.nix { inherit lib; };
  inherit (units) anchor upTarget;

  enabled = units.enabledNamespaces config.networking.namespaces;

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
  # firewall. Both have DefaultDependencies=false and start early.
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
      firewall = units.requiredFirewall n enabled.${n};
    in
    {
      bindsTo = [ (anchor n) ] ++ firewall;
      wants = [ (upTarget n) ];
      after = [ (anchor n) ] ++ firewall;
      socketConfig.NetworkNamespacePath = units.nsPath n;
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
              Name of a namespace declared in `networking.namespaces` to bind this socket
              unit's sockets in. The service it activates must have the same
              `networkNamespace`. Sockets start before the namespace's addresses are
              configured: listen on a port, or set `socketConfig.FreeBind = true` for a
              specific address.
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
