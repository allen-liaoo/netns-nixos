# Limitations

This page lists configuration that doesn't work in a namespace, and what to do instead. Evaluation catches most of it, so `nixos-rebuild` tells you before anything runs. It fails for configuration that picks a networking daemon that doesn't run in a namespace, such as NetworkManager, because the namespace would be left without the interfaces or firewall it's configured with. It warns about the rest. On this page, `config` means a namespace's `networking.namespaces.<name>.config`. [How it works](../design/how-it-works.md) explains the reasons in more detail.

## Doesn't work in a namespace

These options can't work in a namespace, for one of three reasons. Some need a daemon that only one copy of can run on a system, such as systemd-networkd or firewalld. Some are applied by udev, which only sees the host's interfaces. Others, such as the hostname, aren't part of a network namespace at all. The last four rows are common mistakes rather than options, and the [pitfalls in Basics](../guides/basics.md#pitfalls) show them with examples.

| Configuration | Instead |
|---|---|
| `networking.firewall.backend = "firewalld"` in `config` | Use the default nftables firewall, or iptables (`networking.nftables.enable = false`). |
| `networking.interfaces.<if>.macAddress`, `.mtu` or `.wakeOnLan` in `config` | For a moved interface, set them on the host, such as `networking.interfaces.eth1.mtu`: the interface keeps them when it moves. For other interfaces, set them with `ip link set` in `networking.localCommands`, a shell script in `config` that runs in the namespace. |
| `systemd.network.links`, `.netdevs` or `.networks` in `config` | Use `networking.*` options, or `localCommands`. |
| `networking.useNetworkd`, `networking.networkmanager` or `services.resolved` in `config` | Keep NixOS's default scripted networking in the namespace. The host can use any of them. |
| `networking.bridges.<if>.rstp` in `config` | Use a bridge without RSTP. |
| `networking.vswitches` (Open vSwitch) in `config` | Run Open vSwitch on the host, and move its ports into the namespace. |
| `networking.hostName` in `config` | To give a service its own hostname, use systemd's `ProtectHostname=` setting. |
| `networking.proxy` in `config` | Set it on the host. |
| An interface in `config` that isn't in the namespace, such as a VLAN whose parent is on the host | Move the interface in with `networking.namespaces.<name>.interfaces`, or create it in `config`. Evaluation can't see interfaces that `localCommands` creates, so it warns about those too. |
| A WireGuard interface in `config` that ends up in another namespace | Declare the interface in that namespace's `config` instead. To keep its socket in this namespace, set its `socketNamespace` to this namespace's name. |
| A service other than networking in `config`, such as `services.openssh` | Enable the service on the host, and attach it to the namespace with `systemd.services.<name>.networkNamespace`. |
| `openFirewall = true` on an attached service | `openFirewall` opens the host's firewall, not the namespace's. Open the port in the namespace's `config.networking.firewall` instead. |
| A script that names one of the namespace's networking units by its usual name, such as `systemctl restart network-addresses-eth1` | Use the name with the namespace's prefix, such as `netns-<name>-network-addresses-eth1`. |

## Not supported yet

| Configuration | Status |
|---|---|
| `networking.useDHCP`, `networking.interfaces.<if>.useDHCP` | Addresses work, but nameservers learned over DHCP aren't used. Set `networking.nameservers` in `config`. |
| `networking.hosts`, `networking.extraHosts` in `config` | Attached services see the host's `/etc/hosts`, so evaluation warns about them. Set them in the host's `networking.hosts` or `networking.extraHosts` instead. |
| `networking.wg-quick.interfaces` in `config` | Use `networking.wireguard.interfaces` instead. |
| `networking.wireless`, `networking.wireless.iwd` in `config` | wpa_supplicant and iwd don't run from a namespace's configuration. To connect a Wi-Fi interface in a namespace, move it with `interfaces` and run the host's wpa_supplicant in the namespace (see [Basics](../guides/basics.md#wi-fi)). iwd can't run in a namespace. |
| `networking.ifstate` in `config` | The module doesn't support it yet. Use NixOS's scripted networking options, such as `networking.interfaces`. |
| MAC address and MTU of a veth | The module has no options for them yet. Set them with `ip link set` in `localCommands`. |
| A veth with both ends in one namespace | Create the pair with `ip link add` in `localCommands`. |
| A host with `services.nscd.enableNsncd = false` | Attached services look up names through the host's name service cache, so the lookups leave the namespace. Keep NixOS's default, nsncd, which gives each namespace its own cache. |
| podman, `virtualisation.oci-containers`, QEMU taps | The module has no options for them yet. Joining the namespace by hand, through `/run/netns/<name>`, is untested. |
| A namespace created outside NixOS | The module always creates and deletes its own namespaces. This includes a namespace that WireGuard's `socketNamespace` or `interfaceNamespace` names in `config`: declare it with `networking.namespaces.<name>`, or use `"init"` for the namespace itself. |
| `networking.bridges` with members | Bridges without members work, but bridges with members are untested. Two bridges with the same name, one on the host and one in a namespace, can remove each other's members when either is reloaded. |
| A host with `networking.useNetworkd` or `networking.networkmanager` | This is untested, although the namespace's networking doesn't depend on the host's. |


## When an interface is removed

An interface in a namespace can be removed and created again while the system runs. For example, a veth between two namespaces is removed when either namespace stops, and created again when it starts.

Each interface belongs to the systemd unit that creates it or moves it in, such as `veth-<pair>.service` or `netns-<name>-move-<nic>.service`. Everything configured on the interface, such as its addresses or a VLAN over it, stops when that unit stops, and starts again when the unit starts again. The module follows these units, not the interfaces themselves, and that has two consequences:

- **A bridge or bond goes down whenever one of its members is removed.** For example, a bridge with a veth to another namespace goes down when that namespace stops, so its traffic over the other members stops too. The bridge comes back when the namespace starts again.
- **An interface removed without its unit stopping isn't noticed.** If a moved NIC is unplugged, or an interface is deleted with `ip link del`, its unit keeps running. Nothing configured on the interface stops, and nothing is configured again when the interface comes back. Once the interface is back, restart its unit, such as `netns-vpn-move-eth1.service`.

## Shared with the host

A namespace separates only the network, so it uses the host's kernel, programs and users.

- **Kernel modules.** Most networking modules load when they're first used. `fou`, the module for `networking.fooOverUDP`, doesn't: add it to the host's `boot.kernelModules`. A module that isn't part of the kernel, such as AmneziaWG's or Jool's, comes in a package: add the package to the host's `boot.extraModulePackages`, such as `config.boot.kernelPackages.amneziawg`. Evaluation warns about the packages the host lacks.
- **Programs.** To run the namespace's tools, such as `nft` or `wg`, from an attached service or `ip netns exec`, add them to the host's `environment.systemPackages`. Evaluation warns about the ones the host lacks.
- **Users.** A networking service that runs as its own user, such as dhcpcd, needs that user and group declared on the host.
