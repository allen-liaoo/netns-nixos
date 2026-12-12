# netns-nixos

Declarative Linux network namespaces for NixOS, configured with NixOS's own networking options.

```nix
networking.namespaces.vpn = {
  veths.ve-vpn.peer.name = "ve-vpn-host";
  config = {
    networking.interfaces.ve-vpn.ipv4.addresses = [ { address = "10.250.0.2"; prefixLength = 30; } ];
    networking.firewall.allowedTCPPorts = [ 8080 ];
    networking.nameservers = [ "10.64.0.1" ];
  };
};

systemd.services.torrent.networkNamespace = "vpn";
```

Everything under `config` is an ordinary NixOS module: `networking.interfaces`, `networking.firewall`, `networking.nftables.tables`, `networking.nat`, `networking.wireguard`, `networking.nameservers` and `networking.localCommands` work the same way they do on the host, using upstream's code with no changes.

> **LLM Disclaimer:** This project was written by an LLM, with human-in-the-loop checking code and testing.  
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
  imports = [ "${path_to_repo}/modules/netns.nix" ];
}
```

## Options

### `networking.namespaces.<name>`

| Option | Type | Default | Description |
|---|---|---|---|
| `enable` | bool | `true` | Whether to create this namespace |
| `config` | NixOS module | `{ }` | The namespace's networking configuration, using upstream options |
| `interfaces` | list of strings | `[ ]` | Existing host interfaces, such as physical NICs (`[ "eth1" ]`), to move into the namespace. Configure them in `config`. They return to the host when the namespace stops |
| `veths.<ifname>.peer.name` | string | — | Name of the other end of the veth pair |
| `veths.<ifname>.peer.namespace` | null or string | `null` | Namespace of the other end; `null` means the host |
| `sysctl` | attrs of bool, string, int or null | `{ }` | Extra `net.*` sysctls applied inside the namespace |
| `nameservers` | list of strings | read-only | Taken from `config.networking.nameservers` |


### `systemd.services.<name>.networkNamespace`

Name of a declared namespace (null or string). The service gets `NetworkNamespacePath=/run/netns/<name>`, and these are bind-mounted in: the namespace's `resolv.conf`, its nsncd socket if the host uses nsncd, and the namespace's own copies of the `/run` and `/var/lib` directories its networking services use (such as dhcpcd's control socket). It's ordered after `netns-<name>-online.target` and bound to the namespace, so it stops when the namespace does.

## How it works

Each namespace's `config` is evaluated as a nested NixOS configuration, the same way `containers.<name>.config` is. The systemd services that upstream networking modules define there (`nftables`, `network-addresses-*`, `wireguard-*`, …) are redefined on the host as `netns-<name>-<service>` services. Each one gets `NetworkNamespacePath=`, and its hard-coded `/run` and `/var/lib` paths are bind-mounted per namespace. The kernel scopes netlink and `/proc/sys/net` to the caller's namespace, so upstream's scripts work unchanged.

See [docs/internals.md](docs/internals.md) for the nested evaluation's defaults, how upstream's services are copied into the namespace, the generated units and the DNS handling.

## Supported options

- ✅ **Supported:** works and tested (see [Status](#status)).
- 🧪 **Untested:** expected to work, but not tested yet.
- 🚧 **Planned:** not yet implemented.
- ❌ **Not supported:** out of scope. Warns at evaluation time if used.

### Inside `networking.namespaces.<name>.config`

| `networking.` option | Status | Notes |
|---|---|---|
| `interfaces.<if>.ipv4`/`ipv6` (`addresses`, `routes`) | ✅ | |
| `defaultGateway`, `defaultGateway6` | ✅ | |
| `interfaces.<if>.proxyARP`, `enableIPv6`, `tempAddresses` | ✅ | |
| `interfaces.<if>.macAddress`, `.mtu`, `.wakeOnLan` | ❌ | Applied by udev, which never sees interfaces in a namespace. Use `localCommands`, or for a NIC in `namespaces.<name>.interfaces`, set them on the host |
| `interfaces.<if>.virtual` (tun/tap) | 🧪 | |
| `vlans`, `bonds`, `macvlans`, `ipvlans` | ✅ | Parent and member interfaces must be in the namespace |
| `bridges` | 🧪 | Untested with members. A bridge with the same name on the host or in another namespace can detach this one's members on reload |
| `bridges.<if>.rstp` | ❌ | Needs mstpd, a single system-wide daemon |
| `vswitches` | ❌ | Needs Open vSwitch, a single system-wide daemon |
| `sits`, `ipips`, `greTunnels` | ✅ | The tunnel's underlying interface must be in the namespace |
| `fooOverUDP` | ✅ | |
| `wireguard.interfaces` | ✅ | The tunnel's UDP socket is in the namespace too. To keep it on the host, see `interfaceNamespace` below |
| `wg-quick.interfaces` | 🚧 | |
| `firewall.*` | ✅ | Separate from the host's |
| `firewall.*` with `nftables.enable = false` | 🚧 | Interfaces can come up before its rules load |
| `nftables.tables`, `nftables.ruleset` | ✅ | Reloads in place on `nixos-rebuild switch` |
| `nat.*` | ✅ | |
| `useDHCP`, `interfaces.<if>.useDHCP` | 🚧 | DNS servers from DHCP are unused. dhcpcd's user must exist on the host |
| `nameservers`, `search` | ✅ | `domain` is ignored |
| `hosts`, `extraHosts` | 🚧 | The namespace sees the host's `/etc/hosts` |
| `hostName` | ❌ | Belongs to the UTS namespace, so it's the host's. The namespace's DHCP can rename the host |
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
| `useNetworkd`, `networkmanager` | 🧪 | |

| Other option | Status | Notes |
|---|---|---|
| `systemd.services.<name>.networkNamespace` | ✅ | Added by this module |
| `systemd.sockets.<name>.networkNamespace` | 🚧 | |
| `containers.<name>.networkNamespace` | 🚧 | |
| podman, `virtualisation.oci-containers`, QEMU taps | 🚧 | No options. By hand is untested |
| `services.nscd` | ✅ | Lookups resolve in the namespace |
| `services.nscd.enableNsncd = false` | 🚧 | Lookups leak to the host |
| `services.resolved` | ✅ | Set `nameservers` in the namespace |
| `services.<service>.openFirewall` | ❌ | Service modules don't know about `networkNamespace`, so it opens the host's firewall. Use the namespace's |

### Other limitations

- **Not yet implemented:** moving Wi-Fi into a namespace, port forwards from the host into a namespace, MAC and MTU on veths, and adopting a namespace created outside NixOS.
- **An interface that nothing creates** in the namespace (no veth, `virtual`, bridge, VLAN, WireGuard, …) produces a warning; its address service would fail at boot.
- **Interface names over 15 characters** (the Linux limit) aren't caught at evaluation; they fail at boot.
- **Teardown:** a namespace stays alive while processes still use it. NICs listed in a namespace's `interfaces` return to the host when the namespace is stopped, even if processes keep it alive.
- **Evaluation cost:** each namespace adds a NixOS evaluation, much like a declarative container does.

## Status

Verified so far:

- A full NixOS evaluation passes with no failed assertions, and the system derivation instantiates.
- The namespace's copies of upstream's `nftables.service` and `network-addresses-*.service` come out correct, and host-side overrides merge into them.
- Upstream NAT turns forwarding on inside the namespace; the host's ruleset is unchanged.
- Upstream's generated ruleset (firewall, NAT and a user table) loads into a real network namespace.
- Upstream's own VM tests run with the node's networking inside a namespace and its test NICs moved in ([docs/internals.md](docs/internals.md#upstream-tests)). 19 cases from the scripted networking suite pass: `bond`, `caseSensitiveRenaming`, `dhcpDefault`, `dhcpOneIf`, `dhcpReadGroup`, `fou`, `gre`, `ipip`, `ipip-4in6`, `ipvlan`, `loopback`, `macvlan`, `naughtyInterfaceNames`, `privacy`, `routeType`, `sit-6in4`, `sit-fou`, `static` and `vlan-ping`. Under systemd, that covers:
  - the namespace and its units starting in order,
  - NICs moved in with `interfaces`, with static addresses, gateways, DHCPv4 and IPv6 autoconfiguration on them,
  - the namespace's copies of upstream's iptables firewall, bridge, bond, VLAN, macvlan, ipvlan, tunnel, address and dhcpcd services,
  - `BindPaths=` onto rewritten `RuntimeDirectory=`s,
  - an attached service reaching the namespace's services.

  The remaining cases are expected failures, each with its reasons in `expectedFailures.<case>.unsupported`.

Not verified yet:

- `nixos-rebuild switch` reloading the namespace's firewall without restarting attached services,
- a DNS-leak check from an attached service.

## Roadmap

1. VM tests for this module's own features: veths, attached services and their DNS, nsncd, WireGuard `interfaceNamespace`, and NICs returning to the host when a namespace stops. Upstream's suite already covers upstream's networking options.
2. Remaining features: socket-activated services in a namespace (`systemd.sockets.<name>.networkNamespace`), `containers.<name>.networkNamespace`, assertions on veth name length, stopping attached services when the namespace's firewall stops (a kill switch), and adopting namespaces created outside NixOS.
3. Open the upstream discussion. Each workaround here (copying upstream's services into the namespace, the bind-mount redirections, a nested evaluation per namespace) maps to a refactor in nixpkgs that would remove it.

## License

MIT. See [LICENSE](LICENSE).
