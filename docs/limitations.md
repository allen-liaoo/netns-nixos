# Limitations

This page lists what doesn't work in a namespace, and what to do instead. Most of these cases warn when the configuration is evaluated, so `nixos-rebuild` tells you before anything runs.

## Doesn't work in a namespace

These can't work, because of how the kernel, systemd or the program itself works.

| Configuration | Cause | Instead |
|---|---|---|
| `networking.interfaces.<if>.macAddress`, `.mtu`, `.wakeOnLan` in `config` | NixOS applies them through udev, and the host's udev never sees interfaces inside a namespace. | For a moved interface, set them on the host (`networking.interfaces.eth1.mtu`): the move keeps them. For other interfaces, use `networking.localCommands` in `config` (`ip link set dev <if> mtu 1400`). |
| `systemd.network.links`, `.netdevs`, `.networks` in `config` | They're read by udev and systemd-networkd, which don't run in the namespace. | Use `networking.*` options, or `localCommands`. |
| `networking.useNetworkd`, `networking.networkmanager` or `services.resolved` in `config` | Each is a single system-wide daemon with a fixed D-Bus name and fixed paths, so a second copy can't run. | Use NixOS's default scripted networking in the namespace. The host can still use any of them. |
| `networking.firewall.backend = "firewalld"` | firewalld is a single system-wide daemon. | Use the default nftables firewall, or iptables (`networking.nftables.enable = false`). |
| `networking.bridges.<if>.rstp` | RSTP needs mstpd, a single system-wide daemon. | Bridges without RSTP. |
| `networking.vswitches` (Open vSwitch) | Open vSwitch is a pair of system-wide daemons with one database. | Run Open vSwitch on the host and move its ports into the namespace. |
| `networking.hostName` in `config` | The hostname isn't part of the network namespace, so the namespace shares the host's. | To give a service its own hostname, use systemd's `ProtectHostname=`. |
| `networking.proxy` in `config` | It sets environment variables for login sessions, which are the host's. | Set it on the host. |
| Any other service in `config` (`services.openssh`, …) | Only networking services run in the namespace. The rest of a service's configuration (its users, `/etc` files, state) would be lost. | Run the service on the host and attach it with `systemd.services.<name>.networkNamespace`. |
| A script that names one of the namespace's networking units or targets by its usual name, such as `systemctl restart network-addresses-eth1` or `systemctl start network-online.target` | On the host, the namespace's networking units have the namespace's prefix, such as `netns-<name>-network-addresses-eth1`, and the namespace has its own copies of the network targets, such as `netns-<name>-online.target`. A script finds a unit by its name when it runs, so it reaches the host's unit of the usual name, or none. Evaluation warns when a networking service in `config` does this in its own scripts. | Use the prefixed name in the script. |
| `openFirewall = true` on a service attached to a namespace | Service modules don't know the service is attached, so they open the **host's** firewall. | Open the port in the namespace's `config.networking.firewall`. |

## Not supported yet

| Configuration | Status |
|---|---|
| `networking.useDHCP`, `networking.interfaces.<if>.useDHCP` | Addresses work, but nameservers learned over DHCP aren't used: set `networking.nameservers` in `config`. The host must define dhcpcd's user and group. |
| `networking.hosts`, `networking.extraHosts` in `config` | Attached services see the host's `/etc/hosts`. |
| `networking.wg-quick.interfaces` in `config` | Use `networking.wireguard.interfaces`. |
| `networking.wireless`, `networking.wireless.iwd`, Wi-Fi interfaces | Wi-Fi can't be moved into a namespace yet. |
| `networking.ifstate` in `config` | Not supported yet. |
| MAC address and MTU of a veth | Not options yet. Use `localCommands`. |
| A veth with both ends in one namespace | `networking.veths` names each end after the namespace it's in, so a pair's two ends are always in different places. Create such a pair with `ip link add` in `networking.localCommands` of the namespace's `config`. |
| Host with `services.nscd.enableNsncd = false` | Attached services resolve names with the host's DNS. Keep NixOS's default, nsncd. |
| podman, `virtualisation.oci-containers`, QEMU taps | No options yet. Joining `/run/netns/<name>` by hand is untested. |
| A namespace created outside NixOS | The module always creates, and deletes, its own namespaces. |

## When an interface goes away

In a namespace, each veth end, moved NIC and WireGuard interface is created, or moved in, by a systemd unit, such as `veth-<pair>.service` or `netns-<name>-move-<nic>.service`. Everything configured on the interface, such as its addresses, a bridge or VLAN over it, and its sysctls, stops when that unit stops, and starts again when the unit starts again. Two limitations follow from that.

- **A bridge or bond is up only while all of its members exist.** For example, suppose a bridge in namespace `a` has veths to namespaces `b` and `c` as members. Stopping `b` takes the whole bridge down, including its traffic to `c`, and the bridge comes back when `b` starts again. A member that leaves and rejoins a bridge on its own isn't supported yet.
- **An interface that goes away while its unit keeps running isn't followed.** If a moved NIC is unplugged, or an interface is deleted by hand with `ip link del`, the unit that created it stays active. So nothing configured on the interface stops, and nothing starts again when the NIC is plugged back in. To bring the interface back, restart its unit, for example `systemctl restart netns-vpn-move-eth1.service`.

## Untested

| Configuration | What's known |
|---|---|
| `networking.bridges` with member interfaces | Bridges without members work. Two bridges with the same name, on the host and in a namespace or in two namespaces, can detach each other's members on reload. |
| Host with `networking.useNetworkd` or `networking.networkmanager` | The namespace's networking doesn't depend on the host's, but this hasn't been run. |

## Requirements

- **Interfaces must be in the namespace.** Every interface `config` uses has to be created there (a veth, a VLAN, a tunnel, …) or moved in with `interfaces`. That includes a VLAN's, macvlan's or tunnel's parent and a bridge's or bond's members. An interface created by `localCommands` can't be seen at evaluation time, so it gets a warning too.
- **Kernel modules are the host's.** A namespace uses the host's kernel. Most networking modules load when they're first used. `fou` (`networking.fooOverUDP`) doesn't: add it to the host's `boot.kernelModules`.
- **Tools are the host's.** To run the namespace's tools from an attached service or `ip netns exec` (`nft`, `wg`, `dhcpcd`, …), add them to the host's `environment.systemPackages`. Evaluation warns about the ones the host lacks.
- **Users are the host's.** A networking service that runs as its own user, such as dhcpcd, needs that user and group declared on the host.
