# How it works

## Nested evaluation and its defaults

Each namespace's `config` is a **nested NixOS evaluation**, using `nixos/lib/eval-config.nix` the same way `containers.<name>.config` does. It shares the host's `pkgs`, so store paths match and no second nixpkgs is evaluated. It sets a few defaults:

- `boot.isContainer = true`, so the scripted backend drops udev `.device` deps (udev in root never sees links inside another namespace),
- `useDHCP = false`, `nftables.enable = true` and `resolvconf.enable = false`, all at `mkDefault`,
- IPv4 forwarding reset to off at `mkDefault`, because a new namespace copies root's IPv4 `conf/{all,default}`. `networking.nat` still wins.

## How services are harvested

The module then **harvests** the systemd services config that upstream networking modules defined in the nested evaluation, and redefines each one on the host as an ordinary `systemd.services."netns-<ns>-<name>"` entry.

Services are chosen by **provenance**, not by name. A service is harvested if at least one of its definitions (from `options.systemd.services.definitionsWithLocations`) comes from one of these files under `nixos/modules/`:

- `tasks/network-interfaces.nix`, `tasks/network-interfaces-scripted.nix`
- `services/networking/nftables.nix`
- `services/networking/firewall{,-iptables,-nftables}.nix`
- `services/networking/nat{,-iptables,-nftables}.nix`
- `services/networking/wireguard.nix`
- `services/networking/dhcpcd.nix`

New services that upstream adds to these files, such as `<n>-fou-encap` for `networking.fooOverUDP`, are picked up without changes here. A service you tweak inside `config` (`systemd.services.nftables.serviceConfig.…`) is still harvested, because an upstream file also defines it. The internal `networking.namespaces.<name>.extraHarvest` option takes extra service-name regexes, for networking services from other modules.

Anything else the user's `config` enables produces a warning at evaluation time, for example `services.openssh.enable = true` inside `config`. To tell those services apart from what NixOS enables anyway, the module compares against a **baseline**: one nested evaluation with no user modules, shared by all namespaces. The warning also catches upstream moving networking code into a file this list doesn't know about.

- **Dependencies are renamed.** Harvested services get the `netns-<ns>-` prefix; `network-pre.target` becomes `netns-<ns>-pre.target`, and `network.target`, `network-online.target`, `networking-scripted.target` and `multi-user.target` become `netns-<ns>-online.target`. Every harvested service is bound to `netns@<ns>.service`.
- **`NetworkNamespacePath=` is added.** Everything the upstream scripts do to the network goes through netlink (`ip`, `nft`, `wg`) and `/proc/sys/net`, which the kernel scopes to the caller's namespace, so the scripts work unchanged.
- **Hard-coded paths are redirected.** `/run/nixos/network` is bind-mounted from `/run/nixos/netns/<ns>/network`. `RuntimeDirectory=` and `StateDirectory=` entries are moved under `nixos-netns/<ns>/` and bind-mounted back to their original paths, so each namespace gets its own `/run/nftables/deletions.nft`, dhcpcd state and so on.
- **Unit flags are kept.** `restartIfChanged`, `reloadIfChanged` and the other `X-` flags are copied, so `nixos-rebuild switch` reloads the namespace's nftables in place, exactly as it does on root.

Because the result is plain `systemd.services` entries, you can override them like any other service:

```nix
systemd.services.netns-vpn-nftables.serviceConfig.TimeoutStartSec = "30s";
```

Though it may be simpler to configure the services directly under `systemd.services.<name>.networkNamespace`.

If upstream starts deriving another unit field from the high-level service options, evaluation fails with a conflict rather than silently producing a wrong unit.

## Generated units

For a namespace `<ns>`:

| Unit | Purpose |
|---|---|
| `netns@<ns>.service` | Creates `/run/netns/<ns>` and brings `lo` up. It's a config-independent template, so a config change never restarts the namespace |
| `netns-<ns>-sysctl.service` | Global `net.*` sysctls, applied before links come up |
| `netns-<ns>-veth-<ifname>.service` | Creates a veth pair, after the namespace's firewall is loaded |
| `netns-<ns>-pre.target` | Reached when links exist; addressing starts after it |
| `netns-<ns>-<service>.service` | Harvested upstream services (`nftables`, `network-addresses-*`, …) |
| `netns-<ns>-sysctl-links.service` | Per-link `net.ipv{4,6}.conf.<link>.*` sysctls, applied after links exist |
| `netns-<ns>-nsncd.service` | A per-namespace nsncd, only when the host uses nsncd |
| `netns-<ns>-online.target` | The namespace is fully configured; consumers order after it |

It also writes `/etc/netns/<ns>/resolv.conf` when `nameservers` is non-empty.

## DNS

A process in a namespace still reaches root's resolvers through filesystem `AF_UNIX` sockets, so lookups leak through nscd, systemd-resolved or D-Bus. Consumers get the namespace's `resolv.conf` bind-mounted over `/etc/resolv.conf`. If the host runs nsncd, each namespace gets its own nsncd running inside it, with `hosts: files myhostname dns`, and consumers see its socket in place of root's. systemd-resolved's stub listener can't be reached from a namespace.
