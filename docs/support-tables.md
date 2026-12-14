# Support tables

- ✅ **Supported:** works and tested (see [Status](../README.md#status)).
- 🧪 **Untested:** expected to work, but not tested yet.
- 🚧 **Planned:** not yet implemented.
- ❌ **Not supported:** out of scope. Warns at evaluation time if used.

### Inside `networking.namespaces.<name>.config`

| `networking.` option | Status | Notes |
|---|---|---|
| `interfaces.<if>.{ipv4,ipv6}` (`addresses`, `routes`) | ✅ | |
| `interfaces.<if>.tempAddress` | ✅ | |
| `interfaces.<if>.{proxyARP,enableIPv6}` | ✅ | |
| `interfaces.<if>.virtual` (tun/tap) | ✅ | |
| `interfaces.<if>.{macAddress,mtu,wakeOnLan}` | ❌ | Applied by udev, which never sees interfaces in a namespace. Use `localCommands`, or for a NIC in `namespaces.<name>.interfaces`, set them on the host |
| `firewall.*` | ✅ | Separate from the host's. `nixos-firewall-tool` in the namespace needs a host firewall with the same backend |
| `firewall.backend = "firewalld"` | ❌ | Needs firewalld, a single system-wide daemon |
| `firewall.*` with `nftables.enable = false` | ✅ | |
| `nftables.tables`, `nftables.ruleset` | ✅ | Reloads in place on `nixos-rebuild switch` |
| `nat.*` | ✅ | |
| `useDHCP`, `interfaces.<if>.useDHCP` | 🚧 | DNS servers from DHCP are unused. dhcpcd's user must exist on the host |
| `vlans`, `bonds`, `macvlans`, `ipvlans` | ✅(?) | Parent and member interfaces must be in the namespace |
| `bridges` | 🧪 | Untested with members. A bridge with the same name on the host or in another namespace can detach this one's members on reload |
| `bridges.<if>.rstp` | ❌ | Needs mstpd, a single system-wide daemon |
| `vswitches` | ❌ | Needs Open vSwitch, a single system-wide daemon |
| `sits`, `ipips`, `greTunnels` (?) | ✅ | The tunnel's underlying interface must be in the namespace |
| `fooOverUDP` | ✅ | The host must load the `fou` kernel module (`boot.kernelModules`) |
| `wireguard.interfaces` | ✅ | The tunnel's UDP socket is in the namespace too. To keep it on the host, see `interfaceNamespace` below |
| `wg-quick.interfaces` | 🚧 | |
| `nameservers`, `search` | ✅ | `domain` is ignored |
| `hosts`, `extraHosts` | 🚧 | The namespace sees the host's `/etc/hosts` |
| `hostName` | ❌ | Belongs to the UTS namespace, so it's the host's. The namespace's DHCP can rename the host |
| `proxy` | ❌ | Sets environment variables for login sessions, which are the host's. Set it on the host |
| `defaultGateway`, `defaultGateway6` | ✅ | |
| `localCommands` | ✅ | For `ip rule`, MTU and anything else without an option |
| `wireless`, `wireless.iwd` | 🚧 | |
| `ifstate` | 🚧 | |
| `useNetworkd`, `networkmanager` | ❌ | System-wide daemons with a fixed D-Bus name and fixed paths, so a second copy can't run |

| Other option | Status | Notes |
|---|---|---|
| `boot.kernel.sysctl."net.*"` | ✅ | Other keys are ignored |
| `systemd.network.*` (`links`, `netdevs`, `networks`) | ❌ | Read by udev or systemd-networkd, which don't run in the namespace |
| `services.resolved` | ❌ | A system-wide daemon with a fixed D-Bus name, so a second copy can't run |
| Any other `services.*`, `systemd.services.*` | ❌ | Only networking services move into the namespace; the rest of a service's config would be lost. Attach a host service with `networkNamespace` instead |

### On the host

| `networking.` option | Status | Notes |
|---|---|---|
| `interfaces.<if>` for the host's end of a veth | ✅ | Configured as usual |
| `interfaces.<if>` for a NIC in `namespaces.<name>.interfaces` | ✅ | Only `macAddress`, `mtu` and `wakeOnLan`, applied before the move. Addresses warn, since the move drops them |
| `wireguard.interfaces.<if>.interfaceNamespace` | ✅ | The UDP socket stays on the host and the interface goes in the namespace ([wireguard.com/netns](https://www.wireguard.com/netns/)) |
| `nat.forwardPorts` to a namespace's veth address | ✅ | Replies need a way back over the veth. See `portForwards` in netns-extras |
| `useNetworkd`, `networkmanager` | 🧪 | |

| Other option | Status | Notes |
|---|---|---|
| `systemd.services.<name>.networkNamespace` | ✅ | Added by this module |
| `systemd.sockets.<name>.networkNamespace` | ✅ | Added by this module |
| `containers.<name>.networkNamespaceName` | ✅ | Added by this module |
| podman, `virtualisation.oci-containers`, QEMU taps | 🚧 | No options. By hand is untested |
| `services.nscd` | ✅ | Lookups resolve in the namespace |
| `services.nscd.enableNsncd = false` | 🚧 | Lookups leak to the host |
| `services.resolved` | ✅ | Set `nameservers` in the namespace |
| `services.<service>.openFirewall` | ❌ | Service modules don't know about `networkNamespace`, so it opens the host's firewall. Use the namespace's |
