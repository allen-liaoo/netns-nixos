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

Import the module directly in your NixOS modules:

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
| `veths.<ifname>.peer.name` | string | — | Name of the other end of the veth pair |
| `veths.<ifname>.peer.namespace` | null or string | `null` | Namespace of the other end; `null` means root |
| `sysctl` | attrs of bool, string, int or null | `{ }` | Extra `net.*` sysctls applied inside the namespace |
| `nameservers` | list of strings | read-only | Taken from `config.networking.nameservers` |


### `systemd.services.<name>.networkNamespace`

Name of a declared namespace (null or string). The service gets `NetworkNamespacePath=/run/netns/<ns>` and the namespace's `resolv.conf` (and, if the host uses nsncd, the namespace's nsncd socket) bind-mounted in. It's ordered after `netns-<ns>-online.target` and bound to the namespace, so it stops when the namespace does.

## How it works

Each namespace's `config` is evaluated as a nested NixOS configuration, the same way `containers.<name>.config` is. The systemd services that upstream networking modules define there (`nftables`, `network-addresses-*`, `wireguard-*`, …) are redefined on the host as `netns-<ns>-<name>` services. Each one gets `NetworkNamespacePath=`, and its hard-coded `/run` and `/var/lib` paths are bind-mounted per namespace. The kernel scopes netlink and `/proc/sys/net` to the caller's namespace, so upstream's scripts work unchanged.

See [docs/internals.md](docs/internals.md) for the nested evaluation's defaults, how services are harvested, the generated units and the DNS handling.

## Limitations

- **`config` is a whole NixOS configuration, but only networking services are harvested.** Setting `services.openssh.enable` there does nothing except produce a warning. Run non-networking services on the host with `systemd.services.<name>.networkNamespace`.
- **No MAC, MTU or Wake-on-LAN.** Those come from udev `.link` files, which never apply inside a namespace. Set MTU with `networking.localCommands` in `config`.
- **`openFirewall` in host modules opens the root firewall.** Put the ports in the namespace's `config.networking.firewall` instead.
- **Per-namespace DHCP is untested.** dhcpcd is harvested with its directories redirected, but its hook writes `/etc/resolv.conf`, which is a read-only bind, so it fails rather than leaking.
- **Not supported:** RSTP bridges (they need `mstpd` in the namespace), Open vSwitch (one global daemon), and the bridge script's libvirt reattach.
- **Not yet implemented:** moving physical NICs or Wi-Fi into a namespace, port forwards from root, socket units and containers attached by name, ifstate as a backend, and assertions for veth name length.
- **Teardown:** `ip netns delete` only unmounts the namespace file. Processes that are still running keep the namespace alive, and physical NICs return to root only when the last reference goes away.
- **Evaluation cost:** one extra lazy NixOS evaluation per namespace, the same trade-off declarative containers make.

## Status

Verified so far:

- A full NixOS evaluation passes with no failed assertions, and the system derivation instantiates.
- Harvested `nftables.service` and `network-addresses-*.service` units come out correctly redefined, and host-side overrides merge into them.
- Upstream NAT turns forwarding on inside the namespace; root's ruleset is unchanged.
- Upstream's generated ruleset (firewall, NAT and a user table) loads into a real network namespace.

Not verified yet, and the first VM tests to write:

- the units actually starting under systemd,
- `BindPaths=` onto a rewritten `RuntimeDirectory=`, and systemd creating missing bind-mount targets,
- `nixos-rebuild switch` reloading the namespace's firewall without restarting consumers,
- a DNS-leak check from a consumer.

## Roadmap

1. VM tests for this module.
2. Port the remaining pieces from the upstream-shaped prototype: socket attachment, the container hook, veth name-length assertions, consumers bound to the nftables unit for the kill switch, and an `external` adopt mode.
3. Open the upstream discussion. Each workaround here (the service harvester, the bind-mount redirections, a nested evaluation per namespace) maps to a refactor in nixpkgs that would remove it.

## License

MIT. See [LICENSE](LICENSE).
