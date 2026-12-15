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

Everything under `config` is an ordinary NixOS module: `networking.*` works the same way it does on the host (with [exceptions](docs/limitations.md)), using upstream's code with minimal changes.

> **LLM Disclaimer:** This project was written by an clanker, with human in the loop, reading code and testing.  
> **Status: experimental MVP.** Upstream's own networking VM tests run with their networking inside a namespace (see [Testing](#testing)).

## Why

NixOS has no declarative way to create a network namespace and configure its network stack. `networking.firewall` and `networking.nftables` only ever target the host's network namespace, the root namespace ([nixpkgs #372414](https://github.com/NixOS/nixpkgs/issues/372414)). People either hand-roll a `netns@` service or use a purpose-built flake such as VPN-Confinement, which is WireGuard-only and has its own options.

The long-term goal is an upstream `networking.namespaces.<name>` module, which needs refactors in nixpkgs. This repository is the step before that: it shows that the feature already works with **unmodified** upstream modules, while keeping maintenance low. It copies no upstream code and carries no patches.

## How it works

Each namespace's `config` is evaluated as a NixOS configuration of its own, and the networking services NixOS defines there run on the host, inside the namespace, as `netns-<name>-<service>` units, with special handling of systemd services ordering and more. See [docs/how-it-works.md](docs/how-it-works.md) for the units, the order they start in, and what an attached service gets. [docs/limitations.md](docs/limitations.md) lists what doesn't work in a namespace.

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

Opinionated helpers are in a separate module, `nixosModules.netns-extras` (`modules/extras`), which includes this one.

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

## Testing
[![upstream](https://github.com/allen-liaoo/netns-nixos/actions/workflows/upstream.yml/badge.svg)](https://github.com/allen-liaoo/netns-nixos/actions/workflows/upstream.yml)
[![netns](https://github.com/allen-liaoo/netns-nixos/actions/workflows/netns.yml/badge.svg)](https://github.com/allen-liaoo/netns-nixos/actions/workflows/netns.yml)
[![netns-extras](https://github.com/allen-liaoo/netns-nixos/actions/workflows/netns-extras.yml/badge.svg)](https://github.com/allen-liaoo/netns-nixos/actions/workflows/netns-extras.yml)

Besides its own tests, this repository runs NixOS's own networking tests with their networking inside a namespace. [docs/testing](docs/testing/index.md) explains how, what each case is expected to do, and how tests are matched to the options they cover.

## Roadmap

1. Remaining features: Moving Wi-Fi into a namespace, MAC and MTU on veths, and adopting a namespace created outside NixOS.
2. Open the upstream discussion. Each workaround here (copying upstream's services into the namespace, the bind-mount redirections, a nested evaluation per namespace) maps to a refactor in nixpkgs that would remove it.

## License

MIT. See [LICENSE](LICENSE).
