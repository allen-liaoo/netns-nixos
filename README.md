# netns-nixos
Declarative Linux network namespaces for NixOS, configured with NixOS's own networking options.

```nix
networking.namespaces."vpn" = {
  veths.ve-vpn.peer.name = "ve-vpn-host";
  config = {
    networking.interfaces.ve-vpn.ipv4.addresses = [ { address = "10.250.0.2"; prefixLength = 30; } ];
    networking.firewall.allowedTCPPorts = [ 8080 ];
    networking.nameservers = [ "10.64.0.1" ];
  };
};

systemd.services.torrent.networkNamespace = "vpn";
```

Everything under `config` is an ordinary NixOS module: `networking.*` works the same way it does on the host (with [exceptions](#scope)), using upstream's code with minimal changes.

> **LLM Disclaimer:** This project was written by an clanker, with human in the loop, reading code and testing.  
> **Status: experimental MVP.** Upstream's own networking VM tests run with their networking inside a namespace (see [Status](#status)).

## Why

NixOS has no declarative way to create a network namespace and configure its network stack. `networking.firewall` and `networking.nftables` only ever target the host's network namespace, the root namespace ([nixpkgs #372414](https://github.com/NixOS/nixpkgs/issues/372414)). People either hand-roll a `netns@` service or use a purpose-built flake such as VPN-Confinement, which is WireGuard-only and has its own options.

The long-term goal is an upstream `networking.namespaces.<name>` module, which needs refactors in nixpkgs. This repository is the step before that: it shows that the feature already works with **unmodified** upstream modules, while keeping maintenance low. It copies no upstream code and carries no patches.

## Usage

With flakes:

```nix
{
  inputs.netns-nixos.url = "github:<owner>/netns-nixos";

  outputs = { nixpkgs, netns-nixos, ... }: {
    nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
      modules = [ netns-nixos.nixosModules.default ./configuration.nix ];
    };
  };
}
```

Without flakes, import the file directly:

```nix
{
  imports = [ "${path_to_repo}/modules/netns" ];
}
```

Opinionated helpers are in a separate module, `nixosModules.netns-extras` (`modules/extras`), which includes this one. See [Extras](#extras).

### Running services in a namespace

A namespace on its own runs only its networking. To run something inside it, attach it:

| Option | Attaches |
|---|---|
| `systemd.services.<name>.networkNamespace = "vpn"` | a service |
| `systemd.sockets.<name>.networkNamespace = "vpn"` | a socket unit, whose sockets listen inside the namespace. The service it starts must be attached too |
| `containers.<name>.networkNamespaceName = "vpn"` | a NixOS container |

An attached service starts once the namespace is online, uses the namespace's nameservers, and stops when the namespace or its firewall stops.

### Interfaces

A namespace starts with only a loopback interface. It gets others in these ways:

- **Veths** (`veths.<name>.peer.name`): a pair of linked interfaces, one in the namespace and the other on the host or, with `peer.namespace`, in another namespace. Configure each end's addresses where it lives.
- **Moved interfaces** (`interfaces = [ "eth1" ]`): a host interface, such as a physical NIC, moves into the namespace when the namespace starts, and back to the host when it stops. Set its MAC address and MTU on the host (`networking.interfaces.eth1.mtu`), and its addresses in `config`.
- **Interfaces created in `config`**: VLANs, bonds, bridges, macvlans, tunnels, WireGuard and tun/tap (`virtual = true`). They're built on interfaces in the same namespace, so a VLAN's parent must be a veth or a moved interface.
- **WireGuard with its socket on the host**: `networking.wireguard.interfaces.<name>.interfaceNamespace = "vpn"` on the host puts the interface in the namespace, while its encrypted traffic leaves from the host ([wireguard.com/netns](https://www.wireguard.com/netns/)).

### Changing and stopping

`nixos-rebuild switch` updates a namespace in place: the firewall reloads without restarting, and the namespace isn't recreated. `systemctl stop netns@vpn` stops everything attached to the namespace and deletes it. Virtual interfaces are destroyed with it, and moved interfaces go back to the host. A process that joined the namespace outside systemd, such as a shell from `ip netns exec`, keeps it alive until that process exits.

## How it works

Each namespace's `config` is evaluated as a NixOS configuration of its own, and the networking services NixOS defines there run on the host, inside the namespace, as `netns-<name>-<service>` units. See [docs/how-it-works.md](docs/how-it-works.md) for the units, the order they start in, and what an attached service gets. [docs/limitations.md](docs/limitations.md) lists what doesn't work in a namespace.

## Options

### `networking.namespaces.<name>`

| Option | Type | Default | Description |
|---|---|---|---|
| `enable` | bool | `true` | Whether to create this namespace |
| `config` | NixOS module | `{ }` | The namespace's networking configuration, using upstream options |
| `interfaces` | list of strings | `[ ]` | Existing host interfaces, such as physical NICs (`[ "eth1" ]`), to move into the namespace. Configure them in `config`. They return to the host when the namespace stops |
| `veths.<ifname>.peer.name` | string | — | Name of the other end of the veth pair |
| `veths.<ifname>.peer.namespace` | null or string | `null` | Namespace of the other end; `null` means the host |
| `requireFirewall` | bool | `true` | Attached services don't start without the namespace's firewall, and stop when it stops |
| `sysctl` | attrs of bool, string, int or null | `{ }` | Extra `net.*` sysctls applied inside the namespace |
| `nameservers` | list of strings | read-only | Taken from `config.networking.nameservers` |


<!-- ### `systemd.services.<name>.networkNamespace` -->
<!---->
<!-- Name of a declared namespace (null or string). The service gets `NetworkNamespacePath=/run/netns/<name>`, and these are bind-mounted in: the namespace's `resolv.conf`, its nsncd socket if the host uses nsncd, and the namespace's own copies of the `/run` and `/var/lib` directories its networking services use (such as dhcpcd's control socket). It pulls in the whole namespace (`netns-<name>.target`), is ordered after `netns-<name>-online.target`, and is bound to the namespace, so it stops when the namespace does, and to its firewall unless `requireFirewall = false`. -->
<!---->
<!-- ### `systemd.sockets.<name>.networkNamespace` -->
<!---->
<!-- Name of a declared namespace (null or string). The socket unit's sockets are bound in it (`NetworkNamespacePath=`), and it's bound to the namespace and, unless `requireFirewall = false`, its firewall. The service it activates must have the same `networkNamespace`. Sockets start before the namespace has addresses: listen on a port, or set `socketConfig.FreeBind = true`. -->
<!---->
<!-- ### `containers.<name>.networkNamespaceName` -->
<!---->
<!-- Name of a declared namespace (null or string) to run a NixOS container in. It sets upstream's `networkNamespace` to `/run/netns/<name>` and attaches `container@<name>.service` like a service with `networkNamespace`. Prefer it to setting upstream's `networkNamespace` path, which joins the namespace without waiting for it, stopping with it, or using its DNS. Without `privateNetwork`, set `networking.firewall.enable = false` in the container, and put its rules in the namespace's `config`. -->
<!---->
<!-- ### Extras -->
<!---->
<!-- `nixosModules.netns-extras` adds shorthand for configuration that already works with upstream options alone, but where the module has to make choices for you. -->
<!---->
<!-- #### `networking.namespaces.<name>.portForwards` -->
<!---->
<!-- Ports on the host forwarded to a service in the namespace, over a veth to the host (IPv4). -->
<!---->
<!-- ```nix -->
<!-- networking.nat.externalInterface = "eth0"; -->
<!-- networking.namespaces.vpn.portForwards = [ { port = 8080; } ]; -->
<!-- ``` -->
<!---->
<!-- | Option | Type | Default | Description | -->
<!-- |---|---|---|---| -->
<!-- | `proto` | `"tcp"` or `"udp"` | `"tcp"` | | -->
<!-- | `port` | port | — | Port the service listens on in the namespace | -->
<!-- | `hostPort` | port | `port` | Port on the host's `networking.nat.externalInterface` | -->
<!-- | `veth` | null or string | `null` | The veth traffic enters by. Its first IPv4 address in `config` is the DNAT target. `null` means the namespace's only veth to the host | -->
<!-- | `masquerade` | bool | `true` | Masquerade the forward's connections to the host's end of the veth, so replies come back over it whatever the namespace's default route is. The service sees that address as every client's. Needs `networking.nftables.enable` on the host | -->
<!---->
<!-- Each forward becomes: -->
<!---->
<!-- - **On the host:** a `networking.nat.forwardPorts` entry, which turns on `networking.nat` and IPv4 forwarding. -->
<!-- - **In the namespace:** the port opened on the veth only (`networking.firewall.interfaces.<veth>`), not on every interface, so in a VPN namespace it isn't reachable over the tunnel. -->
<!-- - **If `masquerade` is on:** an nftables rule on the host for that forward alone. -->
<!---->
<!-- With `masquerade = false`, the service sees real client addresses, but replies only reach clients the namespace routes over the veth. In a VPN namespace, the default route is the tunnel. Add the route in the namespace's `config`. It applies to all of the namespace's traffic to that network, not only the forward's: -->
<!---->
<!-- ```nix -->
<!-- networking.namespaces.vpn.config.networking.interfaces.ve-vpn.ipv4.routes = [ -->
<!--   { address = "192.168.1.0"; prefixLength = 24; via = "10.250.0.1"; }  # the host's end -->
<!-- ]; -->
<!-- ``` -->
<!---->
<!-- Without extras, this is `networking.nat.forwardPorts` on the host, plus the same firewall opening and return path. For a TCP service that only needs to be reached through the host, a host socket unit with `systemd-socket-proxyd` in the namespace (`networkNamespace`) needs no veth or NAT at all. -->

## Scope

- ✅ **Supported:** works and tested (see [Status](#status)).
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
| `nat.forwardPorts` to a namespace's veth address | ✅ | Replies need a way back over the veth. See [`portForwards`](#networkingnamespacesnameportforwards) |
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


## Status
[![upstream](https://github.com/allen-liaoo/netns-nixos/actions/workflows/upstream.yml/badge.svg)](https://github.com/allen-liaoo/netns-nixos/actions/workflows/upstream.yml)
[![netns](https://github.com/allen-liaoo/netns-nixos/actions/workflows/netns.yml/badge.svg)](https://github.com/allen-liaoo/netns-nixos/actions/workflows/netns.yml)
[![netns-extras](https://github.com/allen-liaoo/netns-nixos/actions/workflows/netns-extras.yml/badge.svg)](https://github.com/allen-liaoo/netns-nixos/actions/workflows/netns-extras.yml)

Verified so far:

- [tests/netns/eval](tests/netns/eval/default.nix): a host evaluates with no failed assertions, the right services move into the namespace, and the expected warnings appear.
- [tests/netns/vm/lifecycle.nix](tests/netns/vm/lifecycle.nix): a namespace boots, reloads its firewall on `switch` without restarting, stops cleanly (returning its NIC to the host) and starts again.
- [tests/netns/vm/firewall.nix](tests/netns/vm/firewall.nix): a namespace's firewall, NAT, user nftables table, `net.*` sysctls and `localCommands` work, and none of it reaches the host.
- [tests/netns/vm/dns.nix](tests/netns/vm/dns.nix): an attached service resolves with the namespace's nameservers and search domains, through nsncd and with its own resolver, and no query leaks to the host's resolver (systemd-resolved).
- [tests/netns/vm/wireguard.nix](tests/netns/vm/wireguard.nix): a tunnel between WireGuard declared in a namespace's `config` and WireGuard on the host with `interfaceNamespace` carries traffic, each with its interface and UDP socket in the right namespace, and the host's end comes back when its namespace restarts.
- [tests/netns/vm/containers.nix](tests/netns/vm/containers.nix): a NixOS container with `networkNamespaceName` runs in the namespace with its interfaces and DNS, stops with it, and comes back in the new one.
- [tests/netns/vm/sockets.nix](tests/netns/vm/sockets.nix): a socket unit listens in the namespace and not on the host, the service it activates runs there, and it stops with the namespace's firewall and with the namespace.
- [tests/netns/vm/tuntap.nix](tests/netns/vm/tuntap.nix): tun and tap interfaces are created in the namespace with their type, owner and address, and a host interface with the same name doesn't start the namespace again.
- [tests/extras/eval](tests/extras/eval/default.nix): each port forward that can't work fails evaluation with its own message, and configures nothing.
- [tests/extras/vm/port-forwards.nix](tests/extras/vm/port-forwards.nix): a LAN client reaches services in namespaces whose default route isn't the veth, through a masqueraded forward and through one routed back by the namespace. A forward with neither fails. Masquerading applies to one forward only, and the ports are open on the veth only.
- [tests/upstream](tests/upstream/default.nix): 29 cases of upstream's networking VM tests (scripted networking, NAT, firewall, IPv6) pass with the node's networking inside a namespace ([docs/internals.md](docs/internals.md#upstream-tests)). The others are expected failures, each with its reasons.

## Roadmap

1. Remaining features: Moving Wi-Fi into a namespace, MAC and MTU on veths, and adopting a namespace created outside NixOS.
2. Open the upstream discussion. Each workaround here (copying upstream's services into the namespace, the bind-mount redirections, a nested evaluation per namespace) maps to a refactor in nixpkgs that would remove it.

## License

MIT. See [LICENSE](LICENSE).
