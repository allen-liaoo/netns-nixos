# Facts about sysctl keys, as boot.kernel.sysctl and sysctl.d(5) write them.
{ lib }:
rec {
  # Input: a key. Output: its components, read the way systemd-sysctl reads
  # it. A leading "-" (ignore a failure to set it) isn't part of the name.
  # When the first separator is ".", "." separates and "/" stands for a "."
  # in a component (net.ipv4.conf.eth0/7.forwarding is interface eth0.7).
  # When the first separator is "/", only "/" separates.
  keyPath =
    key:
    let
      name = lib.removePrefix "-" key;
      firstSeparator = builtins.match "[^./]*([./]).*" name;
      components =
        if firstSeparator != null && lib.head firstSeparator == "/" then
          lib.splitString "/" name
        else
          map (lib.replaceStrings [ "/" ] [ "." ]) (lib.splitString "." name);
    in
    lib.filter (c: c != "") components;

  # Whether a key is in net, the only sysctl tree that's per network namespace.
  isNetKey = key: lib.take 1 (keyPath key) == [ "net" ];

  # Input: a key. Output: the interface it's for, or null for a key that isn't
  # per interface. Per-interface keys are those systemd's udev rule applies
  # when an interface appears: net.ipv{4,6}.{conf,neigh}.<if>.*. The
  # interface can be a glob (isGlob); "all" and "default" aren't interfaces.
  interfaceOf =
    key:
    let
      path = keyPath key;
    in
    if
      lib.length path >= 5
      && lib.head path == "net"
      && lib.elem (lib.elemAt path 1) [
        "ipv4"
        "ipv6"
      ]
      && lib.elem (lib.elemAt path 2) [
        "conf"
        "neigh"
      ]
      && !lib.elem (lib.elemAt path 3) [
        "all"
        "default"
      ]
    then
      lib.elemAt path 3
    else
      null;

  # Whether a key component is a glob(7) pattern.
  isGlob = component: builtins.match ".*[*?[].*" component != null;

  # The prefixes systemd's udev rule limits systemd-sysctl to when interface
  # `i` appears: the keys interfaceOf says are for `i`, and the globs that
  # match it.
  interfacePrefixes =
    i:
    map (group: "/net/${group}/${i}") [
      "ipv4/conf"
      "ipv4/neigh"
      "ipv6/conf"
      "ipv6/neigh"
    ];

  # Input: a namespace's options. Output: the sysctls applied inside it, as
  # { "<key>" = <value>; }: the nested evaluation's boot.kernel.sysctl with
  # the namespace's `sysctl` on top, without keys set to null and keys
  # outside net.
  appliedOf =
    ns:
    lib.filterAttrs (key: value: value != null && isNetKey key) (
      ns.eval.config.boot.kernel.sysctl // ns.sysctl
    );
}
