# How it works

A namespace is configured with ordinary NixOS networking options, and NixOS's own, unmodified modules turn them into the systemd units that set it up. Getting there takes three steps:

1. [**Evaluate**](#evaluating-config) the namespace's `config` as a NixOS configuration of its own.
2. [**Harvest**](#harvesting) the systemd unit configs that the scripted networking backend generates in the evaluation, then modify and rebuild them on the host so they run inside the namespace, in the right order.
3. **Check** the evaluation for configuration that evaluates fine but can't work in a namespace, and warn at build time. [Limitations](../reference/limitations.md) lists these cases.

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
  _host = { };
  vpn = { };
};

systemd.services.torrent.networkNamespace = "vpn";
```

## Evaluating `config`

`networking.namespaces."vpn".config` is evaluated with `nixos/lib/eval-config.nix`, the same way `containers.<name>.config` is. Every NixOS module takes part, unpatched, so an option like `networking.firewall.allowedTCPPorts` does what one expects: the firewall module turns it into an nftables ruleset and a `nftables.service` that loads it.

The evaluation shares the host's `pkgs`. There's no second nixpkgs to evaluate, and the scripts the nested evaluation builds are the same store paths the host's networking units will run.

### Why `config` takes all of NixOS

`config` could instead accept only `networking.*` options, in one of two ways. Both are worse than evaluating all of NixOS.

**Evaluating only the networking modules.** The networking modules set many options outside `networking.*`: `systemd.services`, `boot.kernelModules`, `environment.systemPackages`, `users.users` (for dhcpcd's user) and assertions. Each of those options is declared by a module of its own, so the evaluation would need most of NixOS's modules anyway. Harvesting in particular needs NixOS's systemd module, which turns each service's options into the unit settings that the host reuses.

**Evaluating all of NixOS, but rejecting options outside `networking.*`.** The [upstream test harness](testing/upstream.md) runs NixOS's own networking tests with each test machine's networking moved into a namespace. It uses a machine's whole configuration, including `services.*` and `virtualisation.*`, as the namespace's `config`, so rejecting those options would break it. Rejecting them would also save only one check, the warning about services in `config` that won't run in the namespace. Most configuration that can't work in a namespace is under `networking.*` itself.

The full evaluation costs evaluation time. Each namespace is a complete NixOS evaluation, and one more evaluation, without any configuration of your own, tells the services `config` enables from those that every NixOS system enables.

### Required settings in `config`

The module requires two settings in every namespace's `config`:

- `networking.useNetworkd` has to stay `false`, which is NixOS's default. The module reuses the units that NixOS's scripted networking backend generates. With `useNetworkd = true`, NixOS configures interfaces with systemd-networkd instead, which can't run in a namespace, so evaluation fails.
- `boot.isContainer` is `false`, as on a host. On a host, the scripted backend makes each unit built on an interface depend on the interface's device unit, which systemd creates when udev reports the interface. For example, NixOS generates this unit for the address of `eth1`:

    ```nix
    # nixos/modules/tasks/network-interfaces-scripted.nix, on a host
    systemd.services.network-addresses-eth1 = {
      wantedBy = [ "sys-subsystem-net-devices-eth1.device" ];
      bindsTo  = [ "sys-subsystem-net-devices-eth1.device" ];
      after    = [ "network-pre.target" "sys-subsystem-net-devices-eth1.device" ];
    };
    ```

    udev runs only in the host's namespace and never reports an interface inside another one, so in a namespace, the device unit never appears. The module still needs these dependencies, because they record which unit is built on which interface, and it rewrites them on the host (see [Renaming dependencies](#renaming-dependencies)). In a container, NixOS would leave them out.

## Harvesting

### What's Kept From `config`

Only systemd units cross over from the nested evaluation to the host, and only those that NixOS's networking modules define. A unit is chosen by **provenance**: where its definitions come from. `options.systemd.services.definitionsWithLocations` lists every definition of every service along with the file it came from. A service is harvested if at least one of its definitions comes from one of these files under `nixos/modules/`, which we match by regex:

- `tasks/network-interfaces.nix`, `tasks/network-interfaces-scripted.nix`
- `services/networking/nftables.nix`
- `services/networking/firewall{,-iptables,-nftables}.nix`
- `services/networking/nat{,-iptables,-nftables}.nix`
- `services/networking/wireguard.nix`
- `services/networking/dhcpcd.nix`
- `services/networking/ucarp.nix`
- `services/networking/jool.nix`

Each of these modules configures the network stack it runs in: its services set up interfaces, addresses, routes, firewall rules or NAT through the kernel, which applies them to the namespace the service runs in. So a service from one of them works in the namespace with nothing but its unit. Some of them also need something the host has to provide, such as a user to run as or a kernel module, and evaluation warns about what the host lacks (see [Limitations](../reference/limitations.md)).

For the example, the nested evaluation's services include:

| Service | Defined in | Harvested |
|---|---|---|
| `nftables` | `services/networking/nftables.nix` | yes |
| `network-addresses-ve-vpn`, `network-addresses-eth1` | `tasks/network-interfaces-scripted.nix` | yes |
| `network-local-commands` | `tasks/network-interfaces.nix` | yes |
| `systemd-journald`, `nscd`, `getty@`, … | other modules | no |

Filtering by unit names alone can't do this. Most networking units are named after an interface (`network-addresses-<if>`, `<if>-netdev`, `wireguard-<if>`), and upstream adds new ones over time. With provenance, we don't need to change anything to harvest a service upstream adds to one of these files, such as `<n>-fou-encap` for `networking.fooOverUDP`.

A service needs only one definition from these files. If `config` also sets `systemd.services.nftables.serviceConfig.TimeoutStartSec = "30s"`, `nftables` has two definitions, one from NixOS's `nftables.nix` and one from your file. It's still harvested, with your setting merged in.

Two values that aren't systemd units are carried over too: the nested evaluation's `net.*` sysctls, and its `networking.nameservers` and `networking.search`, which become the namespace's `resolv.conf` (see [DNS](#dns)). Everything else, such as `environment.etc`, `users.users` and udev rules, is dropped. [Limitations](../reference/limitations.md) details what that means.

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
```
```nix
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
- `unitConfig`, with the units it names renamed. 
- `environment`, including `PATH` (see [PATH](#path)).
- The flags `nixos-rebuild switch` reads: `restartIfChanged`, `reloadIfChanged`, `stopIfChanged`. A changed ruleset reloads `netns-vpn-nftables` in place, as it does on the host.
<!-- - `overrideStrategy`, which tells NixOS whether to write a full unit file or a drop-in that extends one. A drop-in only extends a unit file of the same name, and the namespace's copy is renamed. So a harvested drop-in works only if what it extends is renamed with it, as for an instance of a harvested template. Any other harvested drop-in is an error. When the unit sets `overrideStrategy = "asDropin"`, evaluation reports it. Otherwise, NixOS only decides whether a unit is a drop-in when it builds the units, so the build reports it. -->

The result is a plain `systemd.services` entry, so you can override it like any other service, within `config`:

```nix
systemd.services.netns-vpn-nftables.serviceConfig.TimeoutStartSec = "30s";
```

If upstream starts deriving another field from an option we pass, the host derives it too, and evaluation fails with a conflict rather than producing a wrong unit.

### Running inside the namespace

Each harvested service gets `NetworkNamespacePath=/run/netns/vpn`, and nothing else is needed for its scripts to work unchanged. Everything they do to the network goes through netlink (`ip`, `nft`, `wg`) or `/proc/sys/net`, and the kernel applies both to the namespace of the calling process. When `netns-vpn-network-addresses-ve-vpn` runs `ip addr replace 10.250.0.2/30 dev ve-vpn`, it's the namespace's `ve-vpn` that gets the address.

### Renaming dependencies

A harvested unit's dependencies (`after`, `wants`, `wantedBy`, `bindsTo`, …) name units of the nested evaluation. On the host, each name is replaced by the unit that does the same job for the namespace. How a name is replaced depends on what kind of unit it names:

| Kind | In the nested evaluation | On the host | Why |
|---|---|---|---|
| <span class="unit-kind network-target">Network target</span> | `network-pre.target`,  `network.target`,  `network-online.target`,  `multi-user.target` | `netns-vpn-pre.target`,   `netns-vpn-network.target`,  `netns-vpn-online.target`,  `netns-vpn.target` | The namespace's network comes up on its own, so the namespace has its own copies of root's network targets. The copies are chained in the same order as root's. |
| <span class="unit-kind harvested">Harvested unit</span> | `network-addresses-eth1.service` | Prefixed with `netns-<if>-`: `netns-vpn-network-addresses-eth1.service` | The prefix keeps two namespaces, or a namespace and the host, from claiming the same name. A unit's aliases and a template's instances get the prefix too. |
| <span class="unit-kind creator">Creator unit</span> | `sys-subsystem-net-devices-eth1.device` | `netns-vpn-move-eth1.service` | The interface's device unit never appears in a namespace, so the unit that creates the interface takes its place (see below). |
| <span class="unit-kind host">Host unit</span> | `sysinit.target`, `shutdown.target` | unchanged, except in `wantedBy`, `requiredBy` and `upheldBy`, where `netns-vpn.target` takes its place | The unit does the same job for the host and the namespace. A host unit that started a namespace's unit would also bring up the namespace, so only the namespace's target starts them. |
| <span class="unit-kind dropped">Dropped</span> | `sys-subsystem-net-devices-tun0.device`, `dev-net-tun.device`, `resolvconf.service` | nothing | On the host, the name means a different unit: a host device, or a unit that the namespace's `config` turns off. |

**Creator units.** On a host, a unit built on an interface depends on the interface's device unit, such as `sys-subsystem-net-devices-eth1.device`. systemd creates that unit when udev reports the interface. udev never reports an interface inside a namespace, so in a namespace, the device unit never appears. Instead, every interface the module puts in a namespace comes from a unit, which we call the interface's **creator unit**:

- `veth-vpn` creates the veth pair, with `ve-vpn` in the namespace.
- `netns-vpn-move-eth1` moves `eth1` in from the host.
- A WireGuard unit creates its interface: `netns-vpn-wireguard-wg0` for an interface defined in `config`, or the host's `wireguard-wg0` for one with `interfaceNamespace = "vpn"`.

A dependency on one of these interfaces becomes a dependency on its creator unit, so a unit built on the interface stops and starts again with it (see [Units follow their interface](#services-ordering)). A dependency on any other interface is dropped, because on the host, its device unit stands for a host interface of the same name.

Every harvested unit is also bound to and ordered after `netns@vpn.service`, which creates the namespace, so it stops when the namespace does.

### Services Ordering

An arrow means "starts before". The colors are the kinds of units in [Renaming dependencies](#renaming-dependencies): <span class="unit-kind network-target">network targets</span>, <span class="unit-kind harvested">harvested units</span>, <span class="unit-kind creator">creator units</span> and <span class="unit-kind host">host units</span>. The module adds the <span class="unit-kind added">other units</span>, which nothing upstream names.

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

  %% The same colors as the .unit-kind labels (site/overrides/stylesheets/extra.css).
  classDef networkTarget fill:#3b82f633,stroke:#3b82f6
  classDef harvested fill:#22c55e33,stroke:#22c55e
  classDef creator fill:#f9731633,stroke:#f97316
  classDef host fill:#94a3b833,stroke:#94a3b8
  classDef added fill:#a855f733,stroke:#a855f7
  class pre,net,online,up networkTarget
  class fw,addrVeth,addrEth harvested
  class veth,move creator
  class dev,hostUp,svc host
  class ns,sysctl,fwt,linksVeth,linksEth,nsncd added
```

The units in the diagram do the following:

- `netns@vpn` creates the namespace and brings `lo` up. Every other unit of the namespace is bound to it.
- `netns-vpn-sysctl` applies the nested evaluation's `net.*` sysctls before any unit creates an interface, so every interface starts from the `default` values (`net.ipv4.conf.default.*` and its IPv6 counterpart), as on a host. On a host, `systemd-sysctl` applies them, but only to root's namespace.
- `netns-vpn-nftables` is the namespace's firewall, harvested from NixOS's nftables module.
- `netns-vpn-firewall.target` is active while the namespace's firewall is loaded. The creator units wait for it (see Interfaces after the firewall below), and services attached to the namespace stop with it, unless `requireFirewall` is off.
- `veth-vpn` and `netns-vpn-move-eth1` are the creator units of `ve-vpn` and `eth1`. The move unit waits for the host's device unit of `eth1`, because `eth1` has to appear on the host before it can be moved. It moves `eth1` back to the host when it stops.
- `netns-vpn-network-addresses-ve-vpn` and `netns-vpn-network-addresses-eth1` set the addresses and routes of `ve-vpn` and `eth1`.
- `netns-vpn-sysctl-ve-vpn` and `netns-vpn-sysctl-eth1` each apply one interface's sysctls (`net.ipv4.conf.<if>.*`, `net.ipv4.neigh.<if>.*` and their IPv6 counterparts) whenever the interface is created. On a host, a udev rule applies them when an interface appears.
- `netns-vpn-pre.target`, `netns-vpn-network.target` and `netns-vpn-online.target` are reached in that order: once the firewall is loaded and the interfaces exist, once addresses and routes are set, and once the namespace is online.
- `netns-vpn-nsncd` is the namespace's name service cache (see [DNS](#dns)). On a host, `nscd.service` is the cache.
- `netns-vpn.target` brings the namespace up. The host's `multi-user.target` wants it, so the namespace comes up at boot. It wants the units that upstream starts with the system, such as the firewall and dhcpcd, and it's reached once everything in the namespace is up.
- `torrent` is a host service attached to the namespace. It starts once the namespace is online.

The renamed targets carry most of this ordering. The rest follows from interfaces being created by units, rather than found by udev as on a host.

**Interfaces after the firewall.** A namespace must never have an interface without its firewall rules, because traffic over that interface would be unfiltered. So the creator units start only after the namespace's firewall is loaded: they're ordered after `netns-vpn-firewall.target`. The creator units are also ordered before `netns-vpn-pre.target`, because addresses can only be configured once the interfaces exist.

**Units follow their interface.** A unit built on an interface, such as the interface's address unit or a VLAN over it, configures something that exists only while the interface does. In a namespace, an interface goes away and comes back with its creator unit: for example, a veth between two namespaces is deleted and created again whenever either namespace restarts. So a unit built on an interface stops with the interface's creator unit, and starts again whenever the creator unit starts. 

**The network target waits for addresses.** `netns-vpn-network.target` wants every address unit, so services attached to the namespace start only after the namespace's addresses are set.

A configuration change never deletes and recreates the namespace, because nothing in `config` changes `netns@vpn`.

### Per-namespace state

NixOS's networking scripts keep state at fixed paths. For example, `network-addresses-eth1` records the addresses it adds in `/run/nixos/network/addresses/eth1`, and removes the addresses listed there when it stops. If the host and a namespace both had an `eth1`, or two namespaces did, their address units would share that file, and stopping one unit would remove the other's addresses. So the module gives each harvested service its namespace's own copy of each such path, bind-mounted over the path the script uses:

| Path in the script | Backed by |
|---|---|
| `/run/nixos/network` | `/run/nixos/netns/vpn/network` |
| `/run/<d>` for each `RuntimeDirectory=<d>` | `/run/nixos-netns/vpn/<d>` |
| `/var/lib/<d>` for each `StateDirectory=<d>` | `/var/lib/nixos-netns/vpn/<d>` |

systemd creates a service's `RuntimeDirectory=` and `StateDirectory=` directories with the service's owner. The module points these settings at the per-namespace paths, so systemd still creates the directories. As a result, nftables' `/run/nftables/deletions.nft`, and dhcpcd's lease and control socket, belong to the namespace. Services attached to the namespace get the same bind mounts, so `dhcpcd -U` run from one of them reaches the namespace's dhcpcd.

A bind mount changes only what the service's own processes see. systemd reads `PIDFile=` itself, from the host's view of the filesystem, so the module also rewrites a `PIDFile=` under a runtime directory: dhcpcd's `/run/dhcpcd/pid` becomes `/run/nixos-netns/vpn/dhcpcd/pid`.

### PATH

A NixOS service's `path` becomes its `PATH`: `network-addresses-eth1` has `path = [ pkgs.iproute2 ]`, and its script calls `ip` by name. The nested evaluation has already turned `path` into `environment.PATH`, so it's copied with the rest of `environment`. The host would also derive a `PATH` for every service, from its own `systemd.defaultPath`, and the two definitions would conflict. The copied one is kept with `mkForce`: it already includes the default path, from the nested evaluation.

### DNS

A network namespace separates the network, not the filesystem, so a service in a namespace still sees the host's files. Two of those files decide how the service looks up names, and the module gives the namespace its own version of each:

- **`/etc/resolv.conf`** lists the nameservers. With the host's file, a service would send its queries to the host's nameservers through the namespace's routes, which may not reach them. So when `config` sets `networking.nameservers`, the module writes a `resolv.conf` for the namespace, and bind-mounts it over `/etc/resolv.conf` in the namespace's services.
- **`/run/nscd/socket`** reaches the name service cache, which most programs ask instead of reading `resolv.conf`. Through the host's socket, the host's cache would resolve the name in the host's namespace, so the lookup would leave the namespace entirely. In the example, it would go around the VPN. So when the host runs nsncd, NixOS's default cache, each namespace runs its own nsncd, and the namespace's services see its socket in place of the host's.

Two cases aren't covered:

- **A host with glibc's nscd** (`services.nscd.enableNsncd = false`). The namespace doesn't get a cache of its own, so lookups still leak through the host's cache.
- **A host with systemd-resolved, and no `nameservers` in `config`.** The namespace keeps the host's `resolv.conf`, which points at `127.0.0.53` on the host's loopback interface. The namespace has a loopback interface of its own, so lookups fail rather than leak. To fix it, set `nameservers` in `config`.
