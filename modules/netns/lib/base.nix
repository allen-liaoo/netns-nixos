# Defaults for a namespace's nested NixOS evaluation: modules for the nested
# evaluation (see nested.nix), not for the host.
#
# `required` is what any configuration needs to work inside a network
# namespace. `defaults` is this module's choice for user-declared
# namespaces. The upstream-test harness applies only `required`, so upstream
# tests keep their own backend choices.
{ lib }:
{
  required = {
    # The old implementation used to set this to true. With boot.isContainer, 
    # upstream's scripted backend leaves out the device dependency 
    # (sys-subsystem-net-devices-<if>.device)
    # of every unit built on an interface NixOS doesn't create, such as a
    # veth end or a moved NIC. That dependency is the only record of which
    # unit uses which interface; transformDirectiveEntry
    # (lib/unit/directives.nix) translates it. The
    # other effects of isContainer are handled where they matter: dhcpcd's
    # package (dhcpcdWithoutUdev below), and whole-system assertions, which
    # the host doesn't pass on (namespace.nix).
    boot.isContainer = false;
    # resolvconf would write the host's /etc/resolv.conf.
    networking.resolvconf.enable = lib.mkDefault false;
    # devconf_inherit_init_net=0: a new namespace copies root's IPv4
    # conf/{all,default}, so forwarding would be on whenever the host's is.
    # Reset it at the lowest priority (mkOptionDefault), so every upstream
    # module that turns it on still wins: networking.nat (mkOverride 99),
    # and proxyARP, which sets all.forwarding at mkDefault. At mkDefault
    # here too, the two would conflict.
    boot.kernel.sysctl."net.ipv4.conf.all.forwarding" = lib.mkOptionDefault false;
    boot.kernel.sysctl."net.ipv4.conf.default.forwarding" = lib.mkOptionDefault false;
  };

  defaults = {
    networking.useDHCP = lib.mkDefault false;
    networking.nftables.enable = lib.mkDefault true;
  };

  # `pkgs` with dhcpcd built without udev support, for the nested
  # evaluation's `pkgs` module argument. 
  dhcpcdWithoutUdev = pkgs: pkgs // { dhcpcd = pkgs.dhcpcd.override { withUdev = false; }; };
}
