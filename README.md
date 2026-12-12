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
> **Status: experimental MVP.** The module evaluates, the system derivation instantiates, and upstream's generated nftables ruleset has been loaded into a real namespace. **Nothing has run under systemd yet.** VM tests are the next step (see [Status](#status)).

## Why

NixOS has no declarative way to create a network namespace and configure its network stack. `networking.firewall` and `networking.nftables` only ever target the root namespace ([nixpkgs #372414](https://github.com/NixOS/nixpkgs/issues/372414)). People either hand-roll a `netns@` service or use a purpose-built flake such as VPN-Confinement, which is WireGuard-only and has its own options.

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
  imports = [ "${path_to_repo}/network-namespace.nix" ];
}
```

## Options

### `networking.namespaces.<name>`

| Option | Type | Default | Description |
|---|---|---|---|
| `enable` | bool | `true` | Whether to create this namespace |
| `config` | NixOS module | `{ }` | The namespace's networking configuration, using upstream options |
| `interfaces` | list of strings | `[ ]` | Existing interfaces, such as physical NICs, to move in from root. They go back to root when the namespace stops |
| `veths.<ifname>.peer.name` | string | — | Name of the other end of the veth pair |
| `veths.<ifname>.peer.namespace` | null or string | `null` | Namespace of the other end; `null` means root |
| `sysctl` | attrs of bool, string, int or null | `{ }` | Extra `net.*` sysctls applied inside the namespace |
| `nameservers` | list of strings | read-only | Taken from `config.networking.nameservers` |


### `systemd.services.<name>.networkNamespace`

Name of a declared namespace (null or string). The service gets `NetworkNamespacePath=/run/netns/<ns>`, and these are bind-mounted in: the namespace's `resolv.conf`, its nsncd socket if the host uses nsncd, and the namespace's own copies of the `/run` and `/var/lib` directories its networking services use (such as dhcpcd's control socket). It's ordered after `netns-<ns>-online.target` and bound to the namespace, so it stops when the namespace does.

## How it works

Each namespace's `config` is evaluated as a nested NixOS configuration, the same way `containers.<name>.config` is. The systemd services that upstream networking modules define there (`nftables`, `network-addresses-*`, `wireguard-*`, …) are redefined on the host as `netns-<ns>-<name>` services. Each one gets `NetworkNamespacePath=`, and its hard-coded `/run` and `/var/lib` paths are bind-mounted per namespace. The kernel scopes netlink and `/proc/sys/net` to the caller's namespace, so upstream's scripts work unchanged.

See [docs/internals.md](docs/internals.md) for the nested evaluation's defaults, how services are harvested, the generated units and the DNS handling.

## Supported options

- ✅ **Supported:** works, and has been checked at evaluation time.
- 🚧 **Not yet supported:** planned, or expected to work but not checked. Don't rely on it yet.
- ❌ **Not supported:** out of scope.

### Inside `networking.namespaces.<name>.config`

| Option | Status | Notes |
|---|---|---|
| `networking.interfaces.<n>.ipv4`/`ipv6` (`addresses`, `routes`) | ✅ | |
| `networking.defaultGateway`, `networking.defaultGateway6` | ✅ | |
| `networking.interfaces.<n>.proxyARP`, `networking.enableIPv6`, `networking.tempAddresses` | ✅ | |
| `networking.interfaces.<n>.macAddress`, `.mtu`, `.wakeOnLan` | ❌ | Ignored, with a warning. Set MTU with `networking.localCommands`. For a NIC moved in with `interfaces`, set them on the host instead |
| `networking.interfaces.<n>.virtual` (tun/tap) | 🚧 | |
| `networking.bridges`, `vlans`, `bonds`, `macvlans`, `ipvlans` | 🚧 | Parent and member links must be in the same namespace |
| `networking.bridges.<n>.rstp` | ❌ | |
| `networking.sits`, `ipips`, `greTunnels` | 🚧 | |
| `networking.fooOverUDP` | ✅ | |
| `networking.vswitches` | ❌ | Warns |
| `networking.firewall.*` | ✅ | Separate from the host's firewall |
| `networking.firewall.*` with `networking.nftables.enable = false` (iptables) | 🚧 | |
| `networking.nftables.tables`, `networking.nftables.ruleset` | ✅ | Reloads in place on `nixos-rebuild switch` |
| `networking.nat.*` | ✅ | |
| `networking.wireguard.interfaces` | ✅ | The tunnel's socket is inside the namespace too. To keep it on the host, see `interfaceNamespace` below |
| `networking.wg-quick.interfaces` | 🚧 | |
| `networking.localCommands` | ✅ | For anything without an option, such as `ip rule`, extra routing tables or MTU |
| `networking.nameservers`, `networking.search` | ✅ | Used by services attached to the namespace. `networking.domain` is ignored |
| `networking.hosts`, `networking.extraHosts` | 🚧 | Services in the namespace see the host's `/etc/hosts` |
| `networking.useDHCP`, `networking.interfaces.<n>.useDHCP` | 🚧 | DNS servers from DHCP aren't used |
| `boot.kernel.sysctl."net.*"` | ✅ | Other keys are ignored |
| `networking.hostName` | ❌ | Ignored; a network namespace shares the host's hostname. With DHCP, `networking.dhcpcd.setHostname` can set the host's hostname, and warns |
| `networking.useNetworkd`, `systemd.network.*`, `networking.networkmanager` | ❌ | `systemd.network.links` warns |
| `networking.ifstate` | 🚧 | |
| `networking.wireless`, `networking.wireless.iwd` | 🚧 | |
| `services.resolved` | ❌ | |
| Any other `services.*` or `systemd.services.*` | ❌ | Ignored, with a warning. Run the service on the host with `systemd.services.<name>.networkNamespace` |

### On the host

| Option | Status | Notes |
|---|---|---|
| `systemd.services.<name>.networkNamespace` | ✅ | Added by this module |
| `networking.interfaces.<veth peer>` | ✅ | Configure the host's end of a veth as usual |
| `networking.interfaces.<moved NIC>` | ✅ | Only `macAddress`, `mtu` and `wakeOnLan`, which udev applies before the move. Addresses, routes and DHCP warn: the kernel drops them on the move |
| `networking.wireguard.interfaces.<i>.interfaceNamespace` | ✅ | The tunnel's socket stays on the host and the interface goes in the namespace (the [wireguard.com/netns](https://www.wireguard.com/netns/) pattern) |
| `services.nscd` | ✅ | Lookups from the namespace resolve inside it |
| `services.nscd.enableNsncd = false` | 🚧 | DNS lookups from the namespace leak to the host |
| `services.resolved` | ✅ | Set `nameservers` in the namespace; it can't use the host's resolver |
| `networking.useNetworkd`, `networking.networkmanager` | 🚧 | Expected to work alongside namespaces, but untested |
| `systemd.sockets.<name>.networkNamespace` | 🚧 | |
| `containers.<name>.networkNamespace` | 🚧 | |
| podman, `virtualisation.oci-containers`, QEMU taps | 🚧 | |
| `<service>.openFirewall` | ❌ | Opens the host's firewall. Put the ports in the namespace's `config.networking.firewall` instead |

### Other limitations

- **Not yet implemented:** moving Wi-Fi into a namespace, port forwards from the host into a namespace, MAC and MTU on veths, and adopting a namespace created outside NixOS.
- **An interface that nothing creates** in the namespace (no veth, `virtual`, bridge, VLAN, WireGuard, …) produces a warning; its address service would fail at boot.
- **Interface names over 15 characters** (the Linux limit) aren't caught at evaluation; they fail at boot.
- **Teardown:** a namespace stays alive while processes still use it. Moved NICs return to the host when the namespace's units stop, even if it's still alive.
- **Evaluation cost:** each namespace adds a NixOS evaluation, much like a declarative container does.

## Status

Verified so far:

- A full NixOS evaluation passes with no failed assertions, and the system derivation instantiates.
- Harvested `nftables.service` and `network-addresses-*.service` units come out correctly redefined, and host-side overrides merge into them.
- Upstream NAT turns forwarding on inside the namespace; root's ruleset is unchanged.
- Upstream's generated ruleset (firewall, NAT and a user table) loads into a real network namespace.
- Upstream's own VM tests run with the node's networking inside a namespace and its test NICs moved in ([docs/internals.md](docs/internals.md#upstream-tests)). 19 cases from the scripted networking suite pass: `bond`, `caseSensitiveRenaming`, `dhcpDefault`, `dhcpOneIf`, `dhcpReadGroup`, `fou`, `gre`, `ipip`, `ipip-4in6`, `ipvlan`, `loopback`, `macvlan`, `naughtyInterfaceNames`, `privacy`, `routeType`, `sit-6in4`, `sit-fou`, `static` and `vlan-ping`. Under systemd, that covers:
  - the namespace and its units starting in order,
  - NICs moved into the namespace, with static addresses, gateways, DHCPv4 and IPv6 autoconfiguration on them,
  - the harvested iptables firewall, bridges, bonds, VLANs, macvlans, ipvlans, tunnels, addresses and dhcpcd,
  - `BindPaths=` onto rewritten `RuntimeDirectory=`s,
  - a consumer reaching the namespace's units.

  The remaining cases are expected failures, each with its reasons in `expectedFailures.<case>.unsupported`.

Not verified yet:

- `nixos-rebuild switch` reloading the namespace's firewall without restarting consumers,
- a DNS-leak check from a consumer.

## Roadmap

1. VM tests for this module.
2. Port the remaining pieces from the upstream-shaped prototype: socket attachment, the container hook, veth name-length assertions, consumers bound to the nftables unit for the kill switch, and an `external` adopt mode.
3. Open the upstream discussion. Each workaround here (the service harvester, the bind-mount redirections, a nested evaluation per namespace) maps to a refactor in nixpkgs that would remove it.

## License

MIT. See [LICENSE](LICENSE).
