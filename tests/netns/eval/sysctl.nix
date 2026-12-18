# Options upstream implements as net.* sysctls in boot.kernel.sysctl, which
# this module applies inside the namespace (sysctl.nix). Whether the values
# arrive there at runtime is the firewall VM test's job; this checks that
# they evaluate and what upstream asks for.
#
# arp: proxyARP on a veth, and IPv6 off.
{ lib, ... }:
{
  module = {
    networking.veths.arp = {
      ve-arp.namespace = "arp";
      ve-arp-host = { };
    };
    networking.namespaces.arp.config = {
      networking.interfaces.ve-arp.proxyARP = true;
      networking.enableIPv6 = false;
    };
  };

  tests =
    { cfg, ... }:
    let
      sysctl = cfg.networking.namespaces.arp.eval.config.boot.kernel.sysctl;
    in
    {
      # proxyARP also turns on IPv4 forwarding. The namespace's own default
      # turns it off (a new namespace copies the host's), and must give way,
      # or the two definitions conflict.
      testProxyArpAndIPv6Sysctls = {
        expr = lib.getAttrs [
          "net.ipv4.conf.ve-arp.proxy_arp"
          "net.ipv4.conf.all.forwarding"
          "net.ipv6.conf.all.disable_ipv6"
          "net.ipv6.conf.default.disable_ipv6"
        ] sysctl;
        expected = {
          "net.ipv4.conf.ve-arp.proxy_arp" = true;
          "net.ipv4.conf.all.forwarding" = true;
          "net.ipv6.conf.all.disable_ipv6" = true;
          "net.ipv6.conf.default.disable_ipv6" = true;
        };
      };
    };
}
