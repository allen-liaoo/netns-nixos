# networking.namespaces: declarative network namespaces, configured with
# NixOS's own networking options and upstream's code, unchanged.
#
# Each namespace is a nested NixOS evaluation (the same mechanism as
# containers.<name>.config) that contains only networking configuration.
# Every option type, default, apply function and implementation therefore
# comes from upstream. This module only:
#   1. creates the namespace (netns@.service) and its copy of root's network
#      targets (namespace.nix),
#   2. "harvests" the systemd units the upstream networking modules define in
#      the nested evaluation, and redefines them on the host with the
#      namespace name prefixed, NetworkNamespacePath= added, and their
#      hard-coded /run and /var/lib paths bind-mounted per namespace
#      (namespace.nix, lib/harvest.nix, lib/unit),
#   3. applies the nested evaluation's net.* sysctls inside the namespace
#      (sysctl.nix),
#   4. creates veth pairs and moves host interfaces in, since no upstream
#      module can put an interface in another namespace (interfaces.nix),
#   5. gives the namespace its own DNS (dns.nix), attaches host services to it
#      (services.nix), socket units (sockets.nix) and NixOS containers
#      (containers.nix), and orders host WireGuard with interfaceNamespace
#      (wireguard.nix).
# What can't work in a namespace is refused or warned about (lib/unsupported.nix).
{
  imports = [
    ./options.nix
    ./namespace.nix
    ./sysctl.nix
    ./interfaces.nix
    ./dns.nix
    ./services.nix
    ./wireguard.nix
    ./containers.nix
    ./sockets.nix
  ];
}
