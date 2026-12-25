# IP addresses and subnets as the extras' options take them: strings such as
# "192.168.1.10", "fd00::1" or "192.168.1.0/24". Option types and plain
# functions, not a module.
{ lib }:
let
  inherit (lib) types;
  ipv4 = "[0-9]{1,3}(\\.[0-9]{1,3}){3}";
  ipv6 = "[0-9a-fA-F:.]*:[0-9a-fA-F:.]*";
  ipv4Prefix = "/([0-9]|[12][0-9]|3[0-2])";
  ipv6Prefix = "/([0-9]|[1-9][0-9]|1[01][0-9]|12[0-8])";
in
rec {
  # An address without a prefix length.
  ipv4Address = types.strMatching ipv4;
  ipv6Address = types.strMatching ipv6;

  # An address or subnet with its prefix length, such as "192.168.15.1/24".
  ipv4Subnet = types.strMatching "${ipv4}${ipv4Prefix}";
  ipv6Subnet = types.strMatching "${ipv6}${ipv6Prefix}";

  # Either family, with a prefix length.
  ipSubnet = types.either ipv4Subnet ipv6Subnet;

  # Either family, with or without a prefix length.
  ipAddressOrSubnet = types.oneOf [
    ipv4Address
    ipv4Subnet
    ipv6Address
    ipv6Subnet
  ];

  # Whether an address or subnet of the types above is IPv6.
  isIPv6 = lib.hasInfix ":";

  # "192.168.15.1/24" as { address = "192.168.15.1"; prefixLength = 24; }.
  parseSubnet =
    subnet:
    let
      parts = lib.splitString "/" subnet;
    in
    {
      address = lib.elemAt parts 0;
      prefixLength = lib.toInt (lib.elemAt parts 1);
    };
}
