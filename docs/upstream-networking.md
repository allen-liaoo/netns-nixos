# NixOS scripted networking: the units it generates

A reference for the systemd units that NixOS's scripted networking backend (`networking.useNetworkd = false`, the default) and the networking services around it generate: what each one does, when it exists, and how it's ordered. It describes upstream NixOS only, on an ordinary host, and notes where `boot.isContainer = true` changes things.

Checked against nixpkgs `66c57d8321982360dbdfea29dc7815778ae28b97`, by evaluating a host that uses every generator below and reading the generated dependencies. Paths are relative to `nixos/modules/`. Re-check when nixpkgs is bumped: a new generator or a changed dependency shows up as a difference in the evaluated units.

## Modules

| Module | Generates |
|---|---|
| `tasks/network-interfaces.nix` | the options, `network-local-commands`, `.link` files, per-interface sysctls |
| `tasks/network-interfaces-scripted.nix` | address units, netdev units, `networking-scripted.target`, udev rules |
| `services/networking/nftables.nix` | `nftables` |
| `services/networking/firewall*.nix` | the firewall's ruleset: `firewall` with iptables, rules in `nftables` with nftables |
| `services/networking/nat*.nix` | NAT rules: in `firewall`, or a standalone `nat` with iptables and no firewall, or in `nftables` |
| `services/networking/wireguard.nix` | `wireguard-<if>` units and target |
| `services/networking/dhcpcd.nix` | `dhcpcd` |
| `services/networking/ucarp.nix` | `ucarp`: after `network.target`, wanted by `multi-user.target` |
| `services/networking/jool.nix` | `jool-nat64-<instance>` and `jool-siit-<instance>`: after `network.target`, wanted by `multi-user.target` |

## Targets

systemd's network targets ([systemd.special(7)](https://www.freedesktop.org/software/systemd/man/latest/systemd.special.html)) are the backbone:

- `network-pre.target`: the firewall is ordered before it, interface configuration after it. Nothing pulls it in except the firewall (`wants`), so on a host without a firewall it's only an ordering point.
- `network.target`: wanted by `multi-user.target` (scripted networking adds `systemd.targets.network.wantedBy = [ "multi-user.target" ]`), and wants every netdev unit and `network-local-commands`. Address units are *not* wanted by it on a host (see below).
- `network-online.target`: wanted only through units that make the host reachable: the address unit of the default gateway's interface, and `dhcpcd` when there's no static default gateway.
- `networking-scripted.target`: nothing wants it at boot. Address and netdev units are `partOf` it, so `systemctl restart networking-scripted.target` restarts the scripted configuration in one go. That's upstream's documented way to recover the network (comment in `network-interfaces-scripted.nix`).
- `wireguard-<if>.target`: wanted by `multi-user.target`, wants and is after the interface's units.

## Device units and `deviceDependency`

A network interface's device unit is `sys-subsystem-net-devices-<if>.device`, with `<if>` systemd-escaped (`ve-a` becomes `ve\x2da`). systemd creates it when udev reports the interface, and removes it when the interface goes away.

Upstream links its units to interfaces through one helper in `network-interfaces-scripted.nix`, `deviceDependency <if>`:

- for an interface NixOS creates itself (`virtual = true`, bridges, bonds, macvlans, ipvlans, sits, ipips, VLANs, GRE tunnels, vswitches): `<if>-netdev.service`, the unit that creates it;
- for any other interface (a NIC, or one created outside NixOS's options): its device unit;
- for `lo` or none: nothing.

Units use it as `bindsTo` + `after`: they wait for the interface to exist, and stop when it goes. Address units are also `wantedBy` it.

With `boot.isContainer = true`, the second case returns nothing instead of the device unit (a container's interfaces don't come from udev). That's the only thing `isContainer` changes in `deviceDependency`.

## Units

All of these are `Type=oneshot` with `RemainAfterExit=true`, except `dhcpcd` (forking daemon, `Restart=always`) and WireGuard's endpoint-refresh units (`simple`, `Restart=always`). All have default dependencies (implicitly after `sysinit.target`/`basic.target`, and conflicting with `shutdown.target`), except `nftables` and `firewall`, which start early.

The dependencies below are on a host. `<if>` is the unit's own interface; `<dep>` stands for `deviceDependency` of the interface a unit is built on.

### Firewall and NAT

| Unit | Exists when | Dependencies | What it does |
|---|---|---|---|
| `nftables` | `networking.nftables.enable` | `wants`/`before` `network-pre.target`; `after`/`wants` `sysinit.target`; `before`/`conflicts` `shutdown.target`; `wantedBy multi-user.target` | loads the whole ruleset (firewall, NAT, `nftables.tables`) atomically; `reloadIfChanged` |
| `firewall` | iptables firewall (`networking.firewall.enable`, nftables off) | `wants`/`before` `network-pre.target`; `after systemd-modules-load.service`; `before`/`conflicts` `shutdown.target`; `wantedBy sysinit.target` | runs the iptables firewall and NAT scripts; `reloadIfChanged` (a failed reload flushes the rules and leaves the unit active) |
| `nat` | iptables NAT with the firewall off | `after network-pre.target, systemd-modules-load.service`; `wantedBy network.target` | NAT rules only |

### Address units

`network-addresses-<if>`, one for every `networking.interfaces.<if>`. Upstream adds a `networking.interfaces` entry for every bridge and bond member and every VLAN, macvlan and ipvlan parent, so those get one too, even without addresses.

- Dependencies: `after network-pre.target`; `bindsTo`/`after`/`wantedBy <dep of if>`; `wantedBy network-online.target` if it's the default gateway's interface; `after network-addresses-<src>` if the gateway's `source` is on another interface; `partOf networking-scripted.target`.
- Script: `ip link set <if> up`, then `ip addr replace` every address and `ip route add` every route, recording them in `/run/nixos/network/{addresses,routes}/<if>`, and sets the default gateway. `preStop` deletes what was recorded.
- `stopIfChanged = false`: `switch-to-configuration` restarts it instead of stopping it before the switch, so the network doesn't drop.
- A udev rule also wants it: `ACTION=="add", SUBSYSTEM=="net", KERNEL=="<if>", ENV{SYSTEMD_WANTS}="network-addresses-<if>.service"`, for an interface that was already up when the unit was loaded (found in stage 1).
- With `isContainer = true`: no device dependency, and `wantedBy network.target` instead. `lo`'s is always `wantedBy network.target`.

### Netdev units

Each creates one interface, named `<if>-netdev` (`<n>-fou-encap` for FOU). Common to all: `after network-pre.target`, `before network.target`, `wantedBy network.target` and their own device unit `sys-subsystem-net-devices-<if>.device`, and `partOf networking-scripted.target` (except sit). The script deletes an interface of the same name if one exists, creates it, and brings it up; `postStop` deletes it.

| Unit | Option | Built on | Extra dependencies | Notes |
|---|---|---|---|---|
| `<if>-netdev` (tun/tap) | `interfaces.<if>.virtual` | nothing | `bindsTo`/`after dev-net-tun.device` (not with `isContainer`) | `ip tuntap add` |
| `<br>-netdev` | `bridges` | members | `bindsTo`/`after` each member's `<dep>`; `after network-addresses-<member>`; `partOf network.target`; `mstpd.service` with RSTP | enslaves every member under `set -e`: fails if any member is missing. `reloadIfChanged`: a changed member list re-enslaves without recreating the bridge |
| `<vs>-netdev` | `vswitches` | members | needs `ovs-vswitchd` | Open vSwitch |
| `<bond>-netdev` | `bonds` | members | `bindsTo`/`after` each member's `<dep>`; `after network-addresses-<member>` | releases old slaves, creates the bond, sets each member down and enslaves it |
| `<if>-netdev` (macvlan, ipvlan) | `macvlans`, `ipvlans` | parent | `bindsTo`/`after <dep of parent>` | the kernel deletes it with its parent |
| `<n>-fou-encap` | `fooOverUDP` | `local.dev`, if set | `bindsTo`/`after <dep of local.dev>` and `network-addresses-<local.dev>` | `ip fou add`; not an interface of its own |
| `<if>-netdev` (sit, ipip, GRE) | `sits`, `ipips`, `greTunnels` | `dev`, if set | `bindsTo`/`after <dep of dev>` | sit isn't `partOf networking-scripted.target` |
| `<if>-netdev` (VLAN) | `vlans` | parent | `bindsTo`/`after <dep of parent>`; `partOf network.target` | the kernel deletes it with its parent |

A netdev unit built on another NixOS-created interface depends on that interface's netdev unit (a VLAN over `br0` is `bindsTo br0-netdev.service`), and the address unit of a NixOS-created interface is `bindsTo`/`wantedBy` its netdev unit.

### `network-local-commands`

Exists when `networking.localCommands` is set (or resolvconf is on, which appends its static DNS setup). `after network-pre.target`, `before`/`wantedBy network.target`. Runs the commands once.

### WireGuard

For each `networking.wireguard.interfaces.<if>` (scripted backend):

| Unit | Dependencies | What it does |
|---|---|---|
| `wireguard-<if>-key` | `before`/`wantedBy`/`requiredBy wireguard-<if>.service` | generates the private key, with `generatePrivateKeyFile` |
| `wireguard-<if>` | `after network-pre.target`; `before`/`wants network.target` | `modprobe` (not with `isContainer`), creates the interface (in `interfaceNamespace`, if set), sets addresses, key and listen port, runs `preSetup`/`postSetup`; deletes it on stop |
| `wireguard-<if>-peer-<key>` | `after`/`requires`/`wantedBy wireguard-<if>.service`; `after`/`wants network-online.target` | adds the peer and its routes |
| `wireguard-<if>-peer-<key>-refresh` | same | instead of the above, with `dynamicEndpointRefreshSeconds`: a loop re-resolving the endpoint (`simple`, `Restart=always`) |
| `wireguard-<if>.target` | `wantedBy multi-user.target`; `wants`/`after` all of the above | |

`deviceDependency` doesn't know WireGuard interfaces: `networking.interfaces.<wg>` gets a device dependency, not one on `wireguard-<if>`.

### `dhcpcd`

Exists when any interface uses DHCP. `wants network.target`; `wantedBy multi-user.target`, and `network-online.target` when there's no static default gateway, with `before network-online.target`; `wants`/`after resolvconf.service`. A daemon that watches interfaces itself (netlink), so it handles interfaces coming and going without systemd. `stopIfChanged = false`. Built without udev support when `isContainer` is set (udev would never report a container's interfaces).

## What isn't a unit

| Output | From | Effect |
|---|---|---|
| udev rules: `KERNEL=="tun", TAG+="systemd"`, and the `SYSTEMD_WANTS` rule per address unit | scripted | `dev-net-tun.device`; starting address units for interfaces udev found early |
| `systemd.network.links."40-<if>"` (`.link` files) | `network-interfaces.nix`, for every interface | MAC address, MTU, Wake-on-LAN, applied by udev when the interface appears |
| `boot.kernel.sysctl."net.*"` | `network-interfaces.nix` (`proxyARP`, `tempAddresses`, IPv6), NAT (forwarding), … | applied by `systemd-sysctl` at boot, and per interface by systemd's own udev rule (`99-systemd.rules` runs `systemd-sysctl --prefix=/net/ipv4/conf/$name …`) when the interface appears |
| `networking.localCommands` addition | `network-interfaces.nix`, with resolvconf | static DNS through resolvconf |
| `services.mstpd` | bridges with RSTP | the RSTP daemon |
| `powerManagement.resumeCommands` | `dhcpcd.nix` | `systemctl reload dhcpcd.service` after resume |

## Ordering on a host

At boot:

1. `firewall` or `nftables` loads the rules, before `network-pre.target`.
2. After `network-pre.target`: netdev units create interfaces, each after the device or netdev of what it's built on; address units configure interfaces once they exist; `wireguard-<if>` and `network-local-commands` run.
3. `network.target` is reached once the netdev units and local commands are done. Address units aren't part of it on a host: they run whenever their interface's device appears.
4. `network-online.target` waits for the default gateway's address unit, or for `dhcpcd`.
5. WireGuard peers come after `network-online.target`.

## When an interface goes away and comes back

On a host, an interface disappears and reappears when a NIC is unplugged and plugged in again, or when its netdev unit restarts.

- **Stops with it**: every unit that's `bindsTo` its device or netdev unit, through `deviceDependency`. That's what `BindsTo=` + `After=` on a device is for at boot (a VLAN mustn't start before udev has found and renamed its parent); stopping when the device goes is a side effect.
- **Comes back with it**: address units only. They're also `wantedBy` the device (or netdev unit), so a USB NIC plugged in later gets its addresses (the comment above `configureAddrs`). Netdev units are `wantedBy` `network.target` and their *own* device, not their members' or parent's: a bridge whose member was unplugged and plugged in again stays down, and a VLAN whose parent came back doesn't exist again. Upstream's way to recover is `systemctl restart networking-scripted.target`; reacting to links that come and go is networkd's job.
- A netdev unit `bindsTo` another netdev unit isn't `wantedBy` it either: a VLAN over `br0` doesn't come back when `br0-netdev` restarts.
- Per-interface sysctls are applied again by systemd's udev rule when the interface appears.

## With `boot.isContainer = true`

Checked by evaluating the same host both ways. Only these differ in the units above:

- `deviceDependency` returns nothing for interfaces NixOS doesn't create, so their device dependencies are gone from address, netdev and FOU units.
- Address units are `wantedBy network.target`, since there's no device unit to want them.
- tun/tap netdev units have no `dev-net-tun.device` dependency.
- `dhcpcd` is built without udev support.
- `wireguard-<if>` doesn't run `modprobe`.

The udev rules and `.link` files are generated either way.
