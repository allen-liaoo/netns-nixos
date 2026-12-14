# The upstream NixOS tests for networking.* options, by path under
# nixos/tests. A test belongs to the set if its nodes are written in one of
# these files (a trailing "/" means every file below it), whichever
# all-tests.nix attributes and variants call it. Files whose features don't
# work in a namespace stay listed, so they show up with 0% coverage.
#
# A test is listed if its subject is a networking.* option, whether the
# namespace's configuration implements it (harvestFiles,
# modules/netns/lib/harvest.nix) or not, including options that configure a
# tool (networking.ucarp, networking.wireless). A test whose subject is a
# services.* option (tinc) isn't: users attach such a service to a namespace
# with networkNamespace.
#
# Non-networking services the nodes enable, which the harness attaches to
# the namespace (`attachable` in default.nix), as of nixos-26.11:
#   networking/networkd-and-scripted.nix  networking.{scripted,networkd}.*
#       routers (dhcp*, static, macvlan, privacy): kea-dhcp4-server, kea-dhcp6-server, radvd
#       bond: fake-link-settings (the test's own); dhcpHostname client: polkit
#       networkd variant: systemd-networkd, systemd-resolved; fou: fou3-fou-encap
#   networking/networkmanager.nix  NetworkManager, ModemManager, wpa_supplicant, polkit;
#       routers: hostapd, freeradius, systemd-networkd; vwifi-*
#   networking-proxy.nix  none
#   firewall.nix  firewall, firewall-nftables, firewall-firewalld: httpd on every node;
#       firewall-firewalld: firewalld
#   nat.nix  nat.*: nginx, vsftpd on every node
#   ipv6.nix  router: radvd; server: httpd
#   containers-macvlans.nix  container@ (NixOS containers)
#   rstp.nix  mstpd, container@
#   openvswitch.nix  ovsdb, ovs-vswitchd, ovs-delete-transient-ports, vs0-netdev, systemd-networkd
#   wireguard/  basic, namespaces, generated, amneziawg: none;
#       dynamic-refresh: systemd-networkd, wireguard-dynamic-refresh-wg0;
#       networkd: systemd-networkd; wg-quick, amneziawg-quick: wg-quick-wg0, systemd-networkd
#   hostname.nix  none
#   ifstate/  ifstate on every node
#   jool.nix  routers: jool-nat64-default, jool-siit-default; other nodes: webserver
#   rxe.nix  rxe
#   ucarp.nix  ucarp
#   wpa_supplicant.nix  wpa_supplicant(-wlan*), most cases: hostapd, wpa-secrets
[
  "networking/networkd-and-scripted.nix"
  "networking/networkmanager.nix"
  "networking-proxy.nix"
  "firewall.nix"
  "nat.nix"
  "ipv6.nix"
  "containers-macvlans.nix"
  "rstp.nix"
  "openvswitch.nix"
  "wireguard/"
  "hostname.nix"
  "ifstate/"
  "jool.nix"
  "rxe.nix"
  "ucarp.nix"
  "wpa_supplicant.nix"
]
