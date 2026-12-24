# Namespaces on the host, by name: which ones are enabled, their paths, and
# the names of the units this module gives each one. Nothing here depends on
# a namespace's configuration. Plain functions, not a module.
{ lib }:
rec {
  # The declared namespaces that are enabled.
  enabledNamespaces = namespaces: lib.filterAttrs (_: ns: builtins.seq ns.name ns.enable) namespaces;

  # Whether the host resolves names through nsncd, so each namespace gets its
  # own.
  useNsncd = config: config.services.nscd.enable && config.services.nscd.enableNsncd;

  # Namespace n's nsncd socket directory on the host. Every unit in the
  # namespace, harvested or attached, sees it as /run/nscd, so glibc asks the
  # namespace's nsncd rather than the host's, which resolves in the host's
  # namespace. tmpfiles creates it at boot, not nsncd's RuntimeDirectory=, so
  # it exists before nsncd starts and survives nsncd restarts: a bind mount
  # holds on to the directory it was given, and RuntimeDirectory= would
  # replace it on every restart. While nsncd isn't running, the directory has
  # no socket, and glibc resolves in-process, with the namespace's
  # resolv.conf: on NixOS only nscd can load NSS modules such as `resolve`.
  nscdDir = n: "/run/nscd-netns/${n}";

  nsPath = n: "/run/netns/${n}";
  # Every unit of a namespace is bound to this one.
  anchor = n: "netns@${n}.service";
  moveUnit = n: nic: "netns-${n}-move-${nic}";
  # Not netns-*: a pair isn't in one namespace, and netns-<x>-* would collide
  # with the units of a namespace named <x>.
  vethUnit = pair: "veth-${pair}";

  preTarget = n: "netns-${n}-pre.target";
  # Active while the namespace's pre-network units (i.e. the firewall) are.
  # Units that depend on the firewall name this target, not those units, so
  # their unit files don't change with the firewall backend.
  firewallTarget = n: "netns-${n}-firewall.target";
  networkTarget = n: "netns-${n}-network.target";
  onlineTarget = n: "netns-${n}-online.target";
  upTarget = n: "netns-${n}.target";
  # The root targets upstream's networking units hang off -> each namespace's
  # own copy, with the same meaning: systemd's network targets
  # (systemd.special(7)), and multi-user.target for "the namespace is up".
  specialTargets = n: {
    "network-pre.target" = preTarget n;
    "network.target" = networkTarget n;
    "network-online.target" = onlineTarget n;
    "multi-user.target" = upTarget n;
  };
}
