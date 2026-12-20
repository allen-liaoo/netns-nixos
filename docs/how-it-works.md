# How it works

A namespace is configured with ordinary NixOS networking options, and NixOS's own, unmodified modules turn them into the systemd units that set it up. Getting there takes three steps:

1. [**Evaluate**](#evaluating-config) the namespace's `config` as a NixOS configuration of its own.
2. [**Harvest**](#harvesting) the systemd unit configs that the scripted networking backend generate in the evaluation, then modify and rebuild them on the host so they run inside the namespace, in the right order.
3. [**Check**](#detecting-configuration-that-cant-work) the evaluation for configuration that evaluates fine but can't work in a namespace, and warn at build time.

The examples on this page use this configuration:

```nix
networking.namespaces."vpn" = {
  interfaces = [ "eth1" ];
  config = {
    networking.interfaces.ve-vpn.ipv4.addresses = [ { address = "10.250.0.2"; prefixLength = 30; } ];
    networking.interfaces.eth1.ipv4.addresses = [ { address = "192.168.5.2"; prefixLength = 24; } ];
    networking.firewall.allowedTCPPorts = [ 8080 ];
    networking.nameservers = [ "10.64.0.1" ];
  };
};

networking.veths.vpn = {
  ve-vpn.namespace = "vpn";
  ve-vpn-host = { };
};

systemd.services.torrent.networkNamespace = "vpn";
```

## Evaluating `config`

`networking.namespaces."vpn".config` is evaluated with `nixos/lib/eval-config.nix`, the same way `containers.<name>.config` is. Every NixOS module takes part, unpatched, so an option like `networking.firewall.allowedTCPPorts` does what one expects: the firewall module turns it into an nftables ruleset and a `nftables.service` that loads it.

The evaluation shares the host's `pkgs`. There's no second nixpkgs to evaluate, and the scripts the nested evaluation builds are the same store paths the host's networking units will run.

### Why the full NixOS module system in `config`?

`config` could instead accept only `networking.*` options. There are two ways to do that, but both are worse.

**Evaluating only the networking modules.** They aren't self-contained. They define `systemd.services`, `boot.kernelModules`, `environment.systemPackages`, `users.users` (dhcpcd's user), assertions, etc. All of those options have to be declared for the evaluation to work, so we would end up evaluating an extra set of NixOS modules per namespace anyways. Importantly, harvesting needs the systemd module in particular, because we are reusing the scripted backend. 

**Evaluating all of NixOS, but rejecting configs outside `networking.*`.** This complicates how we reuse upstream's NixOS VM tests. The [upstream test harness](testing/upstream.md) uses each test node's whole configuration, `services.*` and `virtualisation.*` included, as a namespace's `config`, then checks that upstream's test script still passes. The pro is that error checking code like [checking for services that won't run](#a-service-that-wont-run) wouldn't be needed. That's the only check that goes away, though. Most of what can't work in a namespace is under `networking.*` itself.

What the full evaluation costs is evaluation time: every namespace is a complete `eval-config.nix` run, plus one baseline evaluation shared by all of them.

### Defaults of `config` NixOS module

We apply some defaults to the module `config`. Most importantly, we set `networking.useNetworkd = false` because our implementation exploits the scripted backend to harvest systemd units.

We leave `boot.isContainer` off, as on a host. The scripted backend then ties each unit to the device unit of every interface it's built on. For example, the address unit of a hardware interface:

```nix
# nixos/modules/tasks/network-interfaces-scripted.nix, on the host
systemd.services.network-addresses-eth1 = {
  wantedBy = [ "sys-subsystem-net-devices-eth1.device" ];
  bindsTo  = [ "sys-subsystem-net-devices-eth1.device" ];
  after    = [ "network-pre.target" "sys-subsystem-net-devices-eth1.device" ];
};
```

udev runs in the host's namespace and never sees an interface inside another namespace, so that device unit would never appear for the namespace's `eth1`. The module replaces or drops such dependencies (see [Renaming dependencies](#renaming-dependencies)). It keeps them in the evaluation because they record which unit is built on which interface. With `boot.isContainer`, upstream would leave them out instead, and have `network.target` want address units.

Not being a container has two other effects, which the module undoes:

- Upstream's dhcpcd module picks its build from `boot.isContainer`. The build for a host waits for udev to report each interface, so the nested evaluation gets the container build instead.
- NixOS modules assert what a whole system needs, such as a root file system and a boot loader. The host passes on only the assertions and warnings of networking modules and of your `config`.

`networking.resolvconf.enable` defaults to `false`, since a harvested script that ran resolvconf would rewrite the host's `/etc/resolv.conf`.

## Harvesting

### What's Kept From `config`

Only systemd units cross over from the nested evaluation to the host, and only those that NixOS's networking modules define. A unit is chosen by **provenance**: where its definitions come from. `options.systemd.services.definitionsWithLocations` lists every definition of every service along with the file it came from. A service is harvested if at least one of its definitions comes from one of these files under `nixos/modules/`, which we match by regex:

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

Filtering by unit names alone can't do this. Most networking units are named after an interface (`network-addresses-<if>`, `<if>-netdev`, `wireguard-<if>`), and upstream adds new ones over time. With provenance, we don't need to change anything to harvest a service upstream adds to one of these files, such as `<n>-fou-encap` for `networking.fooOverUDP`.

A service needs only one definition from these files. If `config` also sets `systemd.services.nftables.serviceConfig.TimeoutStartSec = "30s"`, `nftables` has two definitions, one from NixOS's `nftables.nix` and one from your file. It's still harvested, with your setting merged in.

Two values that aren't systemd units are carried over too: the nested evaluation's `net.*` sysctls, and its `networking.nameservers` and `networking.search`, which become the namespace's `resolv.conf` (see [DNS](#dns)). Everything else, such as `environment.etc`, `users.users` and udev rules, is dropped. [Limitations](limitations.md) details what that means.

### Rebuilding a Unit

A NixOS service has high-level options (`script`, `path`, `after`, `description`), and NixOS derives the unit file's settings from them: `script` becomes a store path in `serviceConfig.ExecStart`, `path` becomes `environment.PATH`, and `after` becomes `unitConfig.After`. We copy the **derived** form to the host's config, so the scripts, environment and settings are exactly the ones upstream built. The settings that name units are renamed in that form too. So a dependency is renamed the same way whether it was set with `after` or directly with `unitConfig.After`.

Here is `nftables.service` in the nested evaluation, and what the host gets:

```nix
# nested evaluation (derived in config)
systemd.services.nftables = {
  unitConfig = {
    After  = "sysinit.target";
    Before = "network-pre.target shutdown.target";
    Wants  = "network-pre.target sysinit.target";
    Conflicts = "shutdown.target";
    Description = "nftables firewall";
  };
  wantedBy = [ "multi-user.target" ];
  reloadIfChanged = true;
  serviceConfig.ExecStart = "/nix/store/…-nftables-rules";
  serviceConfig.RuntimeDirectory = "nftables";
};

# what we put on host's config
systemd.services.netns-vpn-nftables = {
  unitConfig = {
    After   = [ "sysinit.target" "netns@vpn.service" ];
    Before  = [ "netns-vpn-pre.target" "shutdown.target" ];
    Wants   = [ "netns-vpn-pre.target" "sysinit.target" ];
    BindsTo = [ "netns@vpn.service" ];
    Conflicts = [ "shutdown.target" ];
    Description = "nftables firewall";
  };
  wantedBy = [ "netns-vpn.target" ];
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

Each change is covered below. Some things we copy as is:

- `serviceConfig`, so every `Exec*` points at the script the nested evaluation built. `script`, `preStart` and the like aren't passed again.
- `unitConfig`, with the units it names renamed. The high-level dependency options, `description` and `documentation` aren't passed again, because NixOS has already written them into `unitConfig`.
- `environment`, including `PATH` (see [PATH](#path)).
- The flags `nixos-rebuild switch` reads: `restartIfChanged`, `reloadIfChanged`, `stopIfChanged`. A changed ruleset reloads `netns-vpn-nftables` in place, as it does on the host.
- `overrideStrategy`, which tells NixOS whether to write a full unit file or a drop-in that extends one. A drop-in only extends a unit file of the same name, and the namespace's copy is renamed. So a harvested drop-in works only if what it extends is renamed with it, as for an instance of a harvested template. Any other harvested drop-in is an error. When the unit sets `overrideStrategy = "asDropin"`, evaluation reports it. Otherwise, NixOS only decides whether a unit is a drop-in when it builds the units, so the build reports it.

The result is a plain `systemd.services` entry, so you can override it like any other service, within `config`:

```nix
systemd.services.netns-vpn-nftables.serviceConfig.TimeoutStartSec = "30s";
```

If upstream starts deriving another field from an option we pass, the host derives it too, and evaluation fails with a conflict rather than producing a wrong unit.

### Running inside the namespace

Each harvested service gets `NetworkNamespacePath=/run/netns/vpn`, and nothing else is needed for its scripts to work unchanged. Everything they do to the network goes through netlink (`ip`, `nft`, `wg`) or `/proc/sys/net`, and the kernel applies both to the namespace of the calling process. When `netns-vpn-network-addresses-ve-vpn` runs `ip addr replace 10.250.0.2/30 dev ve-vpn`, it's the namespace's `ve-vpn` that gets the address.

### Renaming dependencies

A harvested unit's dependency lists (`after`, `wants`, `wantedBy`, `bindsTo`, …) name units of the nested evaluation. Each name is mapped to the unit with the same meaning on the host:

1. **The namespace has copies of root's network targets.** Upstream's networking units references systemd's network targets, so the namespace gets its own:

    | Nested evaluation | Host | Reached when |
    |---|---|---|
    | `network-pre.target` | `netns-vpn-pre.target` | the firewall is loaded and the interfaces exist |
    | `network.target` | `netns-vpn-network.target` | addresses and routes are set |
    | `network-online.target` | `netns-vpn-online.target` | the namespace is online. Attached services start after this |
    | `multi-user.target` | `netns-vpn.target` | everything in the namespace is up. Wanted by the host's `multi-user.target` |

    The copies are chained in the same order as the host's, so the ordering is preserved.

2. **Every name of a harvested unit gets the `netns-vpn-` prefix.** `network-addresses-eth1.service` becomes `netns-vpn-network-addresses-eth1.service`, and `wireguard-wg0.target` becomes `netns-vpn-wireguard-wg0.target`. A unit's aliases get the prefix too, so that two namespaces, or a namespace and the host, never claim the same name. So do the instances of a harvested template: `foo@bar.service` becomes `netns-vpn-foo@bar.service`, so systemd still loads it from the renamed template, `netns-vpn-foo@.service`. Every setting that names units is renamed, including those NixOS has no option for, such as `PropagatesReloadTo=`.

3. **A dependency on an interface becomes a dependency on what creates it.** A harvested unit records which interface it's built on through a dependency on the interface's device unit, such as `sys-subsystem-net-devices-eth1.device`. On a host, systemd creates that unit when udev reports the interface. udev never reports interfaces inside a namespace, so those device units never appear there, and on the host the same name refers to a host interface. In a namespace, every interface the module provides comes from a unit instead, which we call the interface's **creator unit**: `veth-vpn` creates `ve-vpn`, `netns-vpn-move-eth1` moves `eth1` in, and a WireGuard interface comes from its WireGuard unit (`netns-vpn-wireguard-wg0` for one defined in `config`, or the host's `wireguard-wg0` for one with `interfaceNamespace = "vpn"`). So a dependency on one of these interfaces becomes a dependency on its creator unit, as described in [Units follow their interface](#services-ordering). A dependency on any other interface is dropped, because it would tie the namespace's unit to a host interface of the same name: for example, a VPN client connecting on the host with its own `tun0` would start the namespace's `tun0` unit. In `wantedBy`, the namespace's network target takes the dropped device unit's place, so the unit still starts with the namespace. `dev-net-tun.device`, which tun/tap units wait for on a host, is dropped for the same reason.

4. **Every other name keeps its host meaning.** `sysinit.target` and `shutdown.target` above are the host's. There are two exceptions:

    - **A unit that only the host has.** A name in a harvested unit means the unit of that name in the nested evaluation's system. The host's unit of that name is the same one when both systems have it, or when it comes from systemd itself. It isn't when the namespace's `config` turns the unit off and the host has it. For example, upstream's dhcpcd wants `resolvconf.service`, but the namespace turns resolvconf off. A dependency that does nothing for a missing unit, such as `Wants=` or `After=`, is dropped, because upstream's system also does nothing with it. A dependency that makes a unit fail without the other unit, such as `Requires=`, fails evaluation instead.
    - **The units that start a unit.** A unit's `wantedBy`, `requiredBy` and `upheldBy` name the units that start it: each named unit wants, requires or upholds it. A host unit that started a namespace's unit would also bring up the namespace, so in those options, `netns-vpn.target` takes the place of a host unit. For example, upstream has the host's `sysinit.target` want the iptables firewall, so that the firewall starts early in boot. In the namespace, `netns-vpn.target` starts it, when the namespace comes up. A host unit that isn't a target, such as a host service, has no counterpart in the namespace, so evaluation warns about it.

Every harvested unit is also bound to and ordered after `netns@vpn.service`, which creates the namespace, so it stops when the namespace does.

### Units the module adds

The harvested units cover what NixOS's networking modules do. On the host, some of the rest is done by udev, systemd or the kernel, and some has no counterpart at all, because the root namespace always exists. The module adds a unit for each:

| Unit | What it does | On the host, done by |
|---|---|---|
| `netns@vpn.service` | Creates the namespace and brings `lo` up. Every other unit is bound to it. | nothing: the root namespace always exists |
| `netns-vpn-sysctl.service` | Applies the nested evaluation's `net.*` sysctls, before any interface exists | `systemd-sysctl.service`, which only writes root's |
| `veth-vpn.service` | Creates the veth pair `networking.veths.vpn`, `ve-vpn` in the namespace and `ve-vpn-host` on the host. A pair between two namespaces is bound to both | nothing |
| `netns-vpn-move-eth1.service` | Moves `eth1` into the namespace, and back when it stops | the kernel and udev: a NIC appears when it's found |
| `netns-vpn-sysctl-ve-vpn.service`, `netns-vpn-sysctl-eth1.service` | Each applies one interface's sysctls (`net.ipv4.conf.<if>.*`), whenever the interface is created | a udev rule that applies them when an interface appears |
| `netns-vpn-nsncd.service` | The namespace's name service cache (see [DNS](#dns)) | `nscd.service` |
| `netns-vpn-firewall.target` | Active while the namespace's firewall is loaded. The units that create or move in interfaces wait for it (see [Interfaces after the firewall](#services-ordering)), and services attached to the namespace stop with it, unless `requireFirewall` is off | nothing: a NIC appears when it's found |
| `netns-vpn-pre.target`, `netns-vpn-network.target`, `netns-vpn-online.target` | The namespace's network targets (see [Renaming dependencies](#renaming-dependencies)) | systemd's `network-pre.target`, `network.target`, `network-online.target` |
| `netns-vpn.target` | Brings the namespace up. The host's `multi-user.target` wants it, so the namespace comes up at boot, and it wants the units that upstream starts with the system (the firewall, dhcpcd). It's reached last, once everything in the namespace is up | `multi-user.target` |

### Services Ordering

An arrow means "starts before". Units the module adds have dashed borders. The rest are harvested, except the attached service and the host's units (the device unit and `multi-user.target`).

```mermaid
flowchart TD
  ns["netns@vpn<br/>creates the namespace"]
  sysctl["netns-vpn-sysctl"]
  fw["netns-vpn-nftables<br/>the firewall"]
  fwt(["netns-vpn-firewall.target"])
  dev["sys-subsystem-net-devices-eth1.device<br/>(eth1 appears on the host)"]
  veth["veth-vpn"]
  move["netns-vpn-move-eth1"]
  pre(["netns-vpn-pre.target"])
  addrVeth["netns-vpn-network-addresses-ve-vpn"]
  addrEth["netns-vpn-network-addresses-eth1"]
  linksVeth["netns-vpn-sysctl-ve-vpn"]
  linksEth["netns-vpn-sysctl-eth1"]
  net(["netns-vpn-network.target"])
  nsncd["netns-vpn-nsncd"]
  online(["netns-vpn-online.target"])
  up(["netns-vpn.target<br/>the namespace is up"])
  hostUp(["multi-user.target<br/>(the host's)"])
  svc["torrent<br/>attached service"]

  ns --> sysctl & fw
  sysctl --> veth & move
  fw --> fwt
  fwt --> veth & move
  dev --> move
  veth & move --> pre
  pre --> addrVeth & addrEth & linksVeth & linksEth
  veth --> addrVeth & linksVeth
  move --> addrEth & linksEth
  addrVeth & addrEth & linksVeth & linksEth --> net
  net --> online
  nsncd --> online
  online --> up
  up --> hostUp
  online --> svc
  fwt -. "stops it when the firewall stops" .-> svc

  classDef added stroke-dasharray: 5 3
  class ns,sysctl,fwt,veth,move,pre,linksVeth,linksEth,net,nsncd,online,up added
```

The renamed targets carry most of this ordering. The rest follows from interfaces being created by units, rather than found by udev as on a host.

**Interfaces after the firewall.** A namespace must never have an interface without its firewall rules, because traffic over that interface would be unfiltered. So the creator units start only after the namespace's firewall is loaded: they're ordered after `netns-vpn-firewall.target`, which is active while the firewall is. The firewall is whatever NixOS orders before `network-pre.target`, which is `nftables`, or `firewall` with iptables. The module finds those units by that ordering rather than by name, so this holds whichever backend loads the rules. The creator units are also ordered before `netns-vpn-pre.target`, because addresses can only be configured once the interfaces exist. On a host, NixOS needs neither, because a NIC appears when it's found, not when a unit runs.

The creator units wait for the target rather than for the firewall's own units, so that a creator unit's file changes only when what it creates changes. When you switch to a new configuration (`nixos-rebuild switch`), NixOS restarts every running unit whose unit file changed. Restarting `veth-vpn` would delete the pair and create it again, and everything configured on both of its ends would restart with it.

**Units follow their interface.** A unit built on an interface, such as the interface's address unit or a VLAN over it, configures something that exists only while the interface does. So it should stop when the interface goes away, and start again when the interface comes back. In a namespace, an interface goes away and comes back with its creator unit, and that's routine: a veth between two namespaces is deleted and created again whenever either namespace restarts. So every harvested unit built on `ve-vpn` or `eth1` has three dependencies on the interface's creator unit, `veth-vpn` or `netns-vpn-move-eth1`:

- It's part of the creator unit (`PartOf=`), so it stops and restarts with it.
- It's wanted by the creator unit, so it starts again when the creator unit starts.
- It starts only while the creator unit is active or starting, and never starts it (`Requisite=` with `After=`). A unit in one namespace mustn't start another namespace, and a veth unit belongs to both of its namespaces: if a bridge over veths to two other namespaces could start those veths, starting the bridge would start both namespaces. For the same reason, it also starts only while `netns-vpn-pre.target` is active or starting, that is, while its own namespace is starting or up. A veth unit starts when either of its namespaces starts, and the units on its other end mustn't come up before their namespace has loaded its firewall.

On a host, NixOS gets part of this from udev: an address unit is bound to its interface's device unit and wanted by it, but other units built on an interface only stop with it.

An interface's sysctls (`net.ipv4.conf.<if>.*`) are settings of that interface too, so each interface's sysctls get a unit of their own, such as `netns-vpn-sysctl-ve-vpn`, which follows the interface in the same three ways. On a host, udev applies them whenever the interface appears.

A unit built on an interface that NixOS creates inside the namespace, such as a VLAN over a bridge, follows the unit that creates that interface, the bridge's `br0-netdev`, by the same principle. It's bound to that unit, so it stops with the bridge, and wanted by it, so it starts again with the bridge. NixOS itself only binds the two.

Starting a unit again whenever what it's built on starts is only right for a unit that should run whenever the namespace is up. Every unit that NixOS's networking modules generate is one. A service of your own that `extraHarvest` adds to the namespace might only be started on demand, so it's started this way only if starting the namespace would start it anyway. Otherwise, it only stops with what it's built on.

**The network target waits for addresses.** Services attached to the namespace start after its network is configured, which `netns-vpn-network.target` stands for. So every address unit, whatever creates its interface, is also wanted by that target, which makes the target wait for the addresses at boot. NixOS does the same in a container; on a host, `network.target` doesn't wait for addresses.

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
networking.namespaces."vpn".config.networking.interfaces.eth1.ipv4.addresses = [ { address = "192.168.5.2"; prefixLength = 24; } ];
```

On the host, this configuration waits for the NIC: `network-addresses-eth1` is bound to eth1's device unit. In the namespace, that dependency is gone, and nothing puts `eth1` there. The build succeeds, `netns-vpn-network-addresses-eth1` fails at boot with `Cannot find device "eth1"`, and the rest of the namespace comes up. 

To catch it, the module lists every interface the namespace's `config` names, along with the option that names it:

- each `networking.interfaces.<if>`,
- the parent of each VLAN, macvlan and ipvlan,
- the members of each bridge and bond,
- the `dev` of each sit, ipip and GRE tunnel, and the `local.dev` of each FOU endpoint.

From that it subtracts every interface something puts in the namespace: the ends of `networking.veths` in it, interfaces with `virtual = true`, the bridges, bonds, VLANs, tunnels and WireGuard interfaces `config` creates, host WireGuard interfaces with `interfaceNamespace = "vpn"`, and the NICs listed in `interfaces`. Whatever is left gets a warning:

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
