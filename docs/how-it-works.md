# How it works

A namespace is declared with ordinary NixOS networking options, and NixOS's own, unmodified modules turn them into the units that set it up. Getting there takes three steps:

1. [**Evaluate**](#evaluating-config) the namespace's `config` as a NixOS configuration of its own.
2. [**Harvest**](#harvesting) the systemd unit configs that NixOS's networking modules generate in that evaluation, and rebuild them on the host so they run inside the namespace, in the right order, without stepping on the host's state.
3. [**Check**](#detecting-configuration-that-cant-work) the evaluation for configuration that evaluates fine but can't work in a namespace, and warn at build time.

The examples on this page use this configuration:

```nix
networking.namespaces."vpn" = {
  veths.ve-vpn.peer.name = "ve-vpn-host";
  interfaces = [ "eth1" ];
  config = {
    networking.interfaces.ve-vpn.ipv4.addresses = [ { address = "10.250.0.2"; prefixLength = 30; } ];
    networking.interfaces.eth1.ipv4.addresses = [ { address = "192.168.5.2"; prefixLength = 24; } ];
    networking.firewall.allowedTCPPorts = [ 8080 ];
    networking.nameservers = [ "10.64.0.1" ];
  };
};

systemd.services.torrent.networkNamespace = "vpn";
```

## Evaluating `config`

`networking.namespaces.vpn.config` is evaluated with `nixos/lib/eval-config.nix`, the way `containers.<name>.config` is. Every NixOS module takes part, unpatched, so `networking.firewall.allowedTCPPorts` means what it means on the host: the firewall module turns it into an nftables ruleset and a `nftables.service` that loads it.

The evaluation shares the host's `pkgs`. There's no second nixpkgs to evaluate, and the scripts the nested evaluation builds are the store paths the host's units will run.

### Why not only `networking.*`

`config` could instead accept only `networking.*` options. There are two ways to do that, and both are worse.

**Evaluating only the networking modules.** They aren't self-contained. Besides `networking.*`, they define `systemd.services`, `boot.kernelModules`, `environment.systemPackages`, `users.users` (dhcpcd's user) and assertions, and they read `boot.isContainer`. All of those options have to be declared for the evaluation to work, so you end up importing most of NixOS anyway, or stubbing it, and stubs drift from upstream. Harvesting needs the systemd module in particular, because it turns `script` and `path` into `ExecStart` and `PATH` (see [Rebuilding a unit](#rebuilding-a-unit)). The error messages would also be wrong: `services.openssh.enable` in `config` would fail with ``The option `services.openssh' does not exist``. The option does exist. It just can't run in a namespace.

**Evaluating all of NixOS, but rejecting keys outside `networking.*`.** `services.openssh` would then fail with a clear error, and the [check for services that won't run](#a-service-that-wont-run) wouldn't be needed. That's the only check that goes away, though. Most of what can't work in a namespace is under `networking.*` itself: an [interface nothing creates](#an-interface-nothing-creates), `networking.hostName`, `networkmanager`, `useNetworkd`, `wireless`. The restriction would also reject networking settings that live elsewhere, such as `boot.kernel.sysctl."net.*"` or an override of `systemd.services.nftables`. And upstream's NixOS tests couldn't be reused unchanged: the [upstream test harness](testing/upstream.md) uses each test node's whole configuration, `services.*` and `virtualisation.*` included, as a namespace's `config`, then checks that upstream's test script still passes.

What the full evaluation costs is evaluation time: every namespace is a complete `eval-config.nix` run, plus one baseline evaluation shared by all of them.

### Defaults harvesting needs

The result is a whole NixOS system, most of which is never used. What matters is the units it defines. One default is set because the harvested units depend on it, `boot.isContainer = true`. On the host, the scripted backend hangs the address unit of a hardware interface off udev's device unit:

```nix
# nixos/modules/tasks/network-interfaces-scripted.nix, on the host
systemd.services.network-addresses-eth1 = {
  wantedBy = [ "sys-subsystem-net-devices-eth1.device" ];
  bindsTo  = [ "sys-subsystem-net-devices-eth1.device" ];
  after    = [ "network-pre.target" "sys-subsystem-net-devices-eth1.device" ];
};
```

udev runs in the host's namespace and never sees an interface inside another one, so that device unit would never appear for the namespace's `eth1`. With `boot.isContainer`, upstream drops the device dependencies and has `network.target` want the unit instead, which is something the namespace can provide (see [Renaming dependencies](#renaming-dependencies)).

`networking.resolvconf.enable` also defaults to `false`, since a harvested script that ran resolvconf would rewrite the host's `/etc/resolv.conf`.

## Harvesting

### What's used from `config`

Only units cross over from the nested evaluation to the host, and only those that NixOS's networking modules define. A unit is chosen by **provenance**: where its definitions come from. `options.systemd.services.definitionsWithLocations` lists every definition of every service along with the file it came from. A service is harvested if at least one of its definitions comes from one of these files under `nixos/modules/`:

- `tasks/network-interfaces.nix`, `tasks/network-interfaces-scripted.nix`
- `services/networking/nftables.nix`
- `services/networking/firewall{,-iptables,-nftables}.nix`
- `services/networking/nat{,-iptables,-nftables}.nix`
- `services/networking/wireguard.nix`
- `services/networking/dhcpcd.nix`

For the example, the nested evaluation's services include:

| Service | Defined in | Harvested |
|---|---|---|
| `nftables` | `services/networking/nftables.nix` | yes |
| `network-addresses-ve-vpn`, `network-addresses-eth1` | `tasks/network-interfaces-scripted.nix` | yes |
| `network-local-commands` | `tasks/network-interfaces.nix` | yes |
| `systemd-journald`, `nscd`, `getty@`, … | other modules | no |

Filtering by names alone can't do this. Most networking units are named after an interface (`network-addresses-<if>`, `<if>-netdev`, `wireguard-<if>`), and upstream adds new ones over time. With provenance, a service upstream adds to one of these files, such as `<n>-fou-encap` for `networking.fooOverUDP`, is harvested without a change here.

A service needs only one definition from these files. If `config` also sets `systemd.services.nftables.serviceConfig.TimeoutStartSec = "30s"`, `nftables` has two definitions, one from nftables.nix and one from your file. It's still harvested, with your setting merged in. Top-level `mkIf`s are already discharged in `definitionsWithLocations`, so modules that are switched off contribute nothing.

Targets are picked the same way, from `options.systemd.targets`: `wireguard-<if>.target` (the only thing that pulls in `wireguard-<if>.service`), `networking-scripted.target`, and the networking modules' additions to `network.target`.

Two values that aren't units are carried over too: the nested evaluation's `net.*` sysctls, which `netns-vpn-sysctl.service` applies inside the namespace, and its `networking.nameservers` and `networking.search`, which become the namespace's `resolv.conf` (see [DNS](#dns)). Everything else, such as `environment.etc`, `users.users` and udev rules, is dropped. [Limitations](limitations.md) lists what that costs.

### Rebuilding a unit

A NixOS service has high-level options (`script`, `path`, `after`, `description`), and NixOS derives the unit file's settings from them: `script` becomes a store path in `serviceConfig.ExecStart`, `path` becomes `environment.PATH`, `after` becomes `unitConfig.After`. The nested evaluation has already done this. The host copies the **derived** form, so the scripts, environment and settings are exactly the ones upstream built, and passes only the dependencies in the high-level form, because they have to be renamed.

Here is `nftables.service` in the nested evaluation, and what the host gets:

```nix
# nested evaluation (nftables.nix)
systemd.services.nftables = {
  after    = [ "sysinit.target" ];
  before   = [ "network-pre.target" "shutdown.target" ];
  wants    = [ "network-pre.target" "sysinit.target" ];
  wantedBy = [ "multi-user.target" ];
  reloadIfChanged = true;
  serviceConfig.ExecStart = "/nix/store/…-nftables-rules";
  serviceConfig.RuntimeDirectory = "nftables";
};

# host
systemd.services.netns-vpn-nftables = {
  after    = [ "sysinit.target" "netns@vpn.service" ];
  before   = [ "netns-vpn-pre.target" "shutdown.target" ];
  wants    = [ "netns-vpn-pre.target" "sysinit.target" ];
  wantedBy = [ "netns-vpn.target" ];
  bindsTo  = [ "netns@vpn.service" ];
  reloadIfChanged = true;
  serviceConfig.ExecStart = "/nix/store/…-nftables-rules";       # the same store path
  serviceConfig.NetworkNamespacePath = "/run/netns/vpn";
  serviceConfig.RuntimeDirectory = [ "nixos-netns/vpn/nftables" ];
  serviceConfig.BindPaths = [
    "/run/nixos/netns/vpn/network:/run/nixos/network"
    "/run/nixos-netns/vpn/nftables:/run/nftables"
  ];
};
```

Each change is covered below. What's copied as is:

- `serviceConfig`, so every `Exec*` points at the script the nested evaluation built. `script`, `preStart` and the like aren't passed again.
- `unitConfig`, minus the keys NixOS derives from the dependency options (`After=`, `Wants=`, `Description=`, …). The host derives them again from the renamed lists.
- `environment`, including `PATH` (see [PATH](#path)).
- The flags `nixos-rebuild switch` reads: `restartIfChanged`, `reloadIfChanged`, `stopIfChanged`. A changed ruleset reloads `netns-vpn-nftables` in place, as it does on the host.

The result is a plain `systemd.services` entry, so you can override it like any other service:

```nix
systemd.services.netns-vpn-nftables.serviceConfig.TimeoutStartSec = "30s";
```

If upstream starts deriving another field from a high-level option, the host derives it too, and evaluation fails with a conflict rather than producing a wrong unit.

### Running inside the namespace

Each harvested service gets `NetworkNamespacePath=/run/netns/vpn`, and nothing else is needed for its scripts to work unchanged. Everything they do to the network goes through netlink (`ip`, `nft`, `wg`) or `/proc/sys/net`, and the kernel applies both to the namespace of the calling process. When `netns-vpn-network-addresses-ve-vpn` runs `ip addr replace 10.250.0.2/30 dev ve-vpn`, it's the namespace's `ve-vpn` that gets the address.

### Renaming dependencies

A harvested unit's dependency lists (`after`, `wants`, `wantedBy`, `bindsTo`, …) name units of the nested evaluation. Each name is mapped to the unit with the same meaning on the host:

1. **Root's network targets become the namespace's copies.** Upstream's networking units hang off systemd's network targets, so the namespace gets its own:

    | Nested evaluation | Host | Reached when |
    |---|---|---|
    | `network-pre.target` | `netns-vpn-pre.target` | the firewall is loaded and the interfaces exist |
    | `network.target` | `netns-vpn-network.target` | addresses and routes are set |
    | `network-online.target` | `netns-vpn-online.target` | the namespace is online. Attached services start after this |
    | `multi-user.target` | `netns-vpn.target` | everything in the namespace is up. Wanted by the host's `multi-user.target` |

    The copies are chained in root's order, so the ordering is preserved.

2. **Harvested units get the `netns-vpn-` prefix.** `network-addresses-eth1.service` becomes `netns-vpn-network-addresses-eth1.service`, and `wireguard-wg0.target` becomes `netns-vpn-wireguard-wg0.target`.

3. **Interface device units are dropped.** `boot.isContainer` removes most of them upstream, and the rest are filtered out. On the host, `sys-subsystem-net-devices-tun0.device` is the host's `tun0`. If a VPN client on the host had a `tun0`, a namespace `tun0-netdev` that's `wantedBy` it would start, along with the namespace, whenever that client connected.

4. **Every other name keeps its host meaning.** `sysinit.target` and `shutdown.target` above are the host's.

Every harvested unit is also bound to and ordered after `netns@vpn.service`, which creates the namespace, so it stops when the namespace does.

### Units the module adds

The harvested units cover what NixOS's networking modules do. On the host, some of the rest is done by udev, systemd or the kernel, and some has no counterpart at all, because the root namespace always exists. The module adds a unit for each:

| Unit | What it does | On the host, done by |
|---|---|---|
| `netns@vpn.service` | Creates the namespace and brings `lo` up. Every other unit is bound to it. | nothing: the root namespace always exists |
| `netns-vpn-sysctl.service` | Applies the nested evaluation's `net.*` sysctls, before any interface exists | `systemd-sysctl.service`, which only writes root's |
| `netns-vpn-veth-ve-vpn.service` | Creates the veth pair, `ve-vpn` in the namespace and `ve-vpn-host` on the host | nothing |
| `netns-vpn-move-eth1.service` | Moves `eth1` into the namespace, and back when it stops | the kernel and udev: a NIC appears when it's found |
| `netns-vpn-sysctl-links.service` | Applies per-interface sysctls (`net.ipv4.conf.<if>.*`) once the interfaces exist | a udev rule that applies them when an interface appears |
| `netns-vpn-nsncd.service` | The namespace's name service cache (see [DNS](#dns)) | `nscd.service` |
| `netns-vpn-pre.target`, `netns-vpn-network.target`, `netns-vpn-online.target`, `netns-vpn.target` | The namespace's network targets (see [Renaming dependencies](#renaming-dependencies)) | systemd's `network-pre.target`, `network.target`, `network-online.target`, `multi-user.target` |

### Services Ordering

An arrow means "starts before". Units the module adds have dashed borders. The rest are harvested, except the attached service and the host's device unit.

```mermaid
flowchart TD
  ns["netns@vpn<br/>creates the namespace"]
  sysctl["netns-vpn-sysctl"]
  fw["netns-vpn-nftables<br/>the firewall"]
  dev["sys-subsystem-net-devices-eth1.device<br/>(eth1 appears on the host)"]
  veth["netns-vpn-veth-ve-vpn"]
  move["netns-vpn-move-eth1"]
  pre(["netns-vpn-pre.target"])
  addrVeth["netns-vpn-network-addresses-ve-vpn"]
  addrEth["netns-vpn-network-addresses-eth1"]
  links["netns-vpn-sysctl-links"]
  net(["netns-vpn-network.target"])
  nsncd["netns-vpn-nsncd"]
  online(["netns-vpn-online.target"])
  svc["torrent<br/>attached service"]

  ns --> sysctl & fw
  sysctl --> veth & move
  fw --> veth & move
  dev --> move
  veth & move --> pre
  pre --> addrVeth & addrEth & links
  move --> addrEth
  addrVeth & addrEth & links --> net
  net --> online
  nsncd --> online
  online --> svc
  fw -. "stops it when the firewall stops" .-> svc

  classDef added stroke-dasharray: 5 3
  class ns,sysctl,veth,move,pre,links,net,nsncd,online added
```

The renamed targets carry most of this, but two edges upstream gets from udev have to be added.

**Interfaces after the firewall.** On the host, `network-pre.target` separates the firewall, which is ordered before it, from the units that configure interfaces, which are ordered after it. Interfaces themselves aren't part of that ordering: a NIC appears when udev finds it. In a namespace, a unit creates each interface (`netns-vpn-veth-ve-vpn`) or moves it in (`netns-vpn-move-eth1`), and the address units have to wait for it, so these units are ordered before `netns-vpn-pre.target`. That puts them on the same side of the target as the firewall, and systemd ordering is pairwise: two units both before a target can start in either order. So they're also ordered after the namespace's **pre-network units**: the harvested services upstream orders before `network-pre.target`, which is `nftables`, or `firewall` with iptables. Because they're found by that ordering rather than by name, this holds whichever backend loads the rules, and the namespace never has an interface without its firewall.

**Moved NICs.** On the host, `network-addresses-eth1` is bound to eth1's device unit, so its addresses come back whenever the NIC does. That dependency is gone in the namespace, so the harvested unit is bound to and ordered after `netns-vpn-move-eth1` instead. Moving `eth1` in again re-applies its addresses.

`netns@vpn` itself is a template instance with `restartIfChanged = false`, and per-namespace settings only add a drop-in to it. Since nothing in `config` changes it, a configuration change never deletes and recreates the namespace.

### Per-namespace state

Upstream's scripts write to fixed paths. `network-addresses-eth1` records the addresses it added in `/run/nixos/network/addresses/eth1`, and its stop script removes the addresses listed there. If the host and a namespace, or two namespaces, both have an `eth1`, they would share that file, and stopping one would remove the other's addresses. So each harvested service gets its namespace's own copy, bind-mounted over the path the script uses:

| Path in the script | Backed by |
|---|---|
| `/run/nixos/network` | `/run/nixos/netns/vpn/network` |
| `/run/<d>` for each `RuntimeDirectory=<d>` | `/run/nixos-netns/vpn/<d>` |
| `/var/lib/<d>` for each `StateDirectory=<d>` | `/var/lib/nixos-netns/vpn/<d>` |

The `RuntimeDirectory=` and `StateDirectory=` entries themselves are rewritten to the per-namespace paths, so systemd still creates them with the right owner. nftables' `/run/nftables/deletions.nft`, and dhcpcd's lease and control socket, are then the namespace's own. Attached services get the same bind mounts, so `dhcpcd -U` run from one reaches the namespace's dhcpcd.

Bind mounts only change what the service's own processes see. PID 1 reads `PIDFile=` itself, from the host's view of the filesystem, so a `PIDFile=` under a redirected runtime directory is rewritten too: dhcpcd's `/run/dhcpcd/pid` becomes `/run/nixos-netns/vpn/dhcpcd/pid`.

### PATH

A NixOS service's `path` becomes its `PATH`: `network-addresses-eth1` has `path = [ pkgs.iproute2 ]`, and its script calls `ip` by name. The nested evaluation has already turned `path` into `environment.PATH`, so it's copied with the rest of `environment`. The host would also derive a `PATH` for every service, from its own `systemd.defaultPath`, and the two definitions would conflict. The copied one is kept with `mkForce`: it already includes the default path, from the nested evaluation.

### DNS

A network namespace isolates the network, not the filesystem. A service that has only `NetworkNamespacePath=` still sees the host's files, and those decide how it looks up names. Left alone, that goes wrong in two ways, and the module fixes both.

**`/etc/resolv.conf`.** Without the fix, the service reads the host's `resolv.conf`, and sends the host's nameservers queries from inside the namespace, through the namespace's routes. In the example, a query for the host's LAN resolver goes out through the VPN, or nowhere. The fix: when `config` sets `networking.nameservers`, the module writes `/etc/netns/vpn/resolv.conf` from them and from `networking.search`, and bind-mounts it read-only over `/etc/resolv.conf` in harvested and attached services. `ip netns exec` does that bind mount on its own, but `NetworkNamespacePath=` doesn't.

**The name service cache.** This leak is worse, because the query never enters the namespace at all. glibc programs don't read `resolv.conf` themselves. They ask nscd over the `AF_UNIX` socket `/run/nscd/socket`. A socket with a path is reachable from any namespace that can see the file. Without the fix, a lookup from the namespace reaches the host's nsncd, which resolves it in the host's namespace with the host's nameservers, outside the VPN. The fix: when the host uses nsncd, the namespace gets its own, `netns-vpn-nsncd.service`. It runs inside the namespace with its socket directory at `/run/nscd-netns/vpn`, and every unit in the namespace, harvested or attached, sees that directory as `/run/nscd`. tmpfiles creates the directory at boot, so it's there before nsncd starts and stays the same directory across nsncd's restarts. While nsncd isn't running, glibc finds no socket and resolves in-process. On NixOS only nscd can load NSS modules such as `resolve`, so in-process lookups use `dns`, which reads the namespace's `resolv.conf`. Its `nsswitch.conf` looks hosts up with `files myhostname dns` only, leaving out the host's NSS modules (such as `resolve`), which would ask the host's resolver.

Two cases aren't covered:

- **A host with glibc's nscd** (`services.nscd.enableNsncd = false`). The namespace gets no cache of its own, so lookups from attached services still go to the host's nscd and leak as described above.
- **A host with systemd-resolved, and no `nameservers` in `config`.** The namespace keeps the host's `resolv.conf`, which points at resolved's stub on `127.0.0.53`. That address is on the host's loopback, and the namespace's `lo` is a different interface, so lookups fail. They don't leak. Set `nameservers` in `config`.

## Detecting configuration that can't work

The nested evaluation accepts anything NixOS accepts, and some of it evaluates and builds fine but can't work in a namespace. The module looks for these cases in the nested evaluation and the host's configuration, and reports each one as a warning when the configuration is evaluated, before anything runs. The nested evaluation's own assertions and warnings are passed on too, prefixed with `networking.namespaces.vpn.config`.

### An interface nothing creates

Suppose the example left out `interfaces = [ "eth1" ]`, but kept the address in `config`:

```nix
networking.namespaces."vpn" = {
  veths.ve-vpn.peer.name = "ve-vpn-host";
  config.networking.interfaces.eth1.ipv4.addresses = [ { address = "192.168.5.2"; prefixLength = 24; } ];
};
```

On the host, this configuration waits for the NIC: `network-addresses-eth1` is bound to eth1's device unit. In the namespace, that dependency is gone, and nothing puts `eth1` there. The build succeeds, `netns-vpn-network-addresses-eth1` fails at boot with `Cannot find device "eth1"`, and the rest of the namespace comes up. 

To catch it, the module lists every interface the namespace's `config` names, along with the option that names it:

- each `networking.interfaces.<if>`,
- the parent of each VLAN, macvlan and ipvlan,
- the members of each bridge and bond,
- the `dev` of each sit, ipip and GRE tunnel, and the `local.dev` of each FOU endpoint.

From that it subtracts every interface something puts in the namespace: its veths, the peers of other namespaces' veths that point at it, interfaces with `virtual = true`, the bridges, bonds, VLANs, tunnels and WireGuard interfaces `config` creates, host WireGuard interfaces with `interfaceNamespace = "vpn"`, and the NICs listed in `interfaces`. Whatever is left gets a warning:

```
networking.namespaces.vpn.config: networking.interfaces.eth1: eth1 is configured but isn't in
the namespace: nothing creates it there or moves it in. If it's a host NIC, list it in
networking.namespaces.<n>.interfaces to move it in; …
```

An interface created by `networking.localCommands` can't be seen at evaluation time, so it gets this warning too.

### A service that won't run

Suppose `config` enables a service that isn't networking:

```nix
networking.namespaces.vpn.config.services.openssh.enable = true;
```

`sshd.service` exists in the nested evaluation, but sshd.nix isn't one of the harvested files, so nothing runs it. To find services like this, the module compares the nested evaluation's enabled services with a **baseline**: the same nested evaluation with no user modules, shared by all namespaces. A service that's enabled, not harvested and not in the baseline comes from `config`, and gets a warning:

```
networking.namespaces.vpn.config: these services don't run in the namespace: sshd.service.
Run them on the host with systemd.services.<name>.networkNamespace = "vpn", …
```

Without the baseline, every namespace would warn about journald, getty and the other services any NixOS system enables. The same check also catches upstream moving networking code into a file the harvest list doesn't know about.

### Provenance, again

Some checks use provenance the same way harvesting does, to tell what upstream generates from what the user wrote:

- **`systemd.network.links`, `netdevs`, `networks`.** The scripted backend writes a `.link` entry for every interface, which never takes effect in a namespace and is harmless. One the user writes, to rename an interface or set its MTU, has a definition from outside the networking modules, so it's reported: udev never sees the namespace's interfaces, and systemd-networkd doesn't run there.
- **Users and groups.** Harvested services are scanned for `User=`, `Group=` and `SupplementaryGroups=`. dhcpcd runs as `dhcpcd`, and the nested evaluation's `users.users` isn't carried over, so if the host doesn't declare that user, the service would fail with `217/USER`.
- **Kernel modules and tools.** The networking modules' definitions of `boot.kernelModules` and `environment.systemPackages` are compared with the host's. Most modules load on demand and the tools are only needed by hand, so these are advisory warnings.

The other checks follow the same pattern, comparing the nested evaluation with the host: a different `networking.hostName` (the hostname isn't per network namespace), `macAddress`, `mtu` or `wakeOnLan` (applied by udev), `networking.proxy` (sets the host's session variables), and system-wide daemons such as firewalld and Open vSwitch. [Limitations](limitations.md) lists them with what to do instead.
