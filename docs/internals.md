# How it works

## Nested evaluation and its defaults

Each namespace's `config` is a **nested NixOS evaluation**, using `nixos/lib/eval-config.nix` the same way `containers.<name>.config` does. It shares the host's `pkgs`, so store paths match and no second nixpkgs is evaluated; only dhcpcd differs (below). Its defaults live in `modules/netns/lib/base.nix`, in two groups.

`required`, which any configuration needs inside a namespace:

- `boot.isContainer = false`, so the scripted backend keeps the udev `.device` dependencies that record which unit is built on which interface (`transformDirectiveEntry` in `lib/unit/directives.nix` translates them; udev in root never sees interfaces inside another namespace). Of the other effects of not being a container, dhcpcd's udev build is replaced by its no-udev build (`dhcpcdWithoutUdev`, set on the `pkgs` module argument), and whole-system assertions and warnings aren't passed on (`passedOnDefs` in `lib/harvest.nix`),
- `resolvconf.enable = false` at `mkDefault`, because resolvconf would write the host's `/etc/resolv.conf`,
- IPv4 forwarding reset to off at the lowest priority (`mkOptionDefault`), because a new namespace copies root's IPv4 `conf/{all,default}`. Anything upstream that turns it on still wins: `networking.nat`, and `proxyARP`, which sets it at `mkDefault`.

`rootNamespaceIs <ns>`, also required, maps upstream's names for the root network namespace to the namespace. A namespace's `config` is written like a host's networking, so a name for root's networking means the namespace's, as root's network targets do (see the target chain below). Upstream's only such name is WireGuard's `"init"`, in `interfaceNamespace` and `socketNamespace`. An option declaration with only an `apply` function turns it into the namespace's name before upstream builds the start script. Upstream reaches `"init"` through PID 1 (`ip link set … netns 1`), and PID 1's network namespace depends on the unit's PID namespace: by default it's the host's root namespace, and with `PrivatePIDs=` it's the unit's own. The namespace's name reaches `/run/netns/<ns>` from any PID namespace.

`defaults`, this module's choices for namespaces you declare, both at `mkDefault`: `useDHCP = false`, so dhcpcd runs only on the interfaces it's enabled for rather than on every interface, and `nftables.enable = true`, because nftables replaces a ruleset atomically and keeps the old one if the new one fails to load (see `requireFirewall` under Attached services). The upstream-test harness applies only `required`, so upstream tests keep their own backend choices.

## How services are harvested

The module then **harvests** the systemd services config that upstream networking modules defined in the nested evaluation, and redefines each one on the host as an ordinary `systemd.services."netns-<ns>-<name>"` entry.

Services are chosen by **provenance**, not by name. A service is harvested if at least one of its definitions (from `options.systemd.services.definitionsWithLocations`) comes from one of these files under `nixos/modules/`:

- `tasks/network-interfaces.nix`, `tasks/network-interfaces-scripted.nix`
- `services/networking/nftables.nix`
- `services/networking/firewall{,-iptables,-nftables}.nix`
- `services/networking/nat{,-iptables,-nftables}.nix`
- `services/networking/wireguard.nix`
- `services/networking/dhcpcd.nix`
- `services/networking/ucarp.nix`
- `services/networking/jool.nix`

A module goes on this list when its services configure the network namespace they run in, and need nothing else from the nested evaluation to do it. Before adding one, check what the module defines besides services:

- `RuntimeDirectory=` and `StateDirectory=` get per-namespace copies on their own. Any other path the services hard-code needs a redirect of its own (see "Hard-coded paths are redirected" below).
- A system-wide daemon or D-Bus name the services talk to rules the module out, as for NetworkManager and mstpd (see Won't be supported).
- Host config the module adds (users, kernel modules and module packages, tools) is reported by `hostGapsOf` without changes, because that function goes by the same provenance.

Jool qualifies, because a Jool instance lives in the network namespace that adds it. Its kernel module is out of tree (`boot.extraModulePackages`), so it's a host requirement. ucarp qualifies, because it only sends advertisements on its interface and runs its up and down scripts there.

New services that upstream adds to these files, such as `<n>-fou-encap` for `networking.fooOverUDP`, are picked up without changes here. A service you tweak inside `config` (`systemd.services.nftables.serviceConfig.…`) is still harvested, because an upstream file also defines it. The internal `networking.namespaces.<name>.extraHarvest` option takes extra service-name regexes, for networking services from other modules. A template instance (`foo@bar`) is harvested whenever its template (`foo@`) is, since it belongs with the template.

Anything else the user's `config` enables produces a warning at evaluation time, for example `services.openssh.enable = true` inside `config`. To tell those services apart from what NixOS enables anyway, the module compares against a **baseline**: one nested evaluation with no user modules, shared by all namespaces. The warning also catches upstream moving networking code into a file this list doesn't know about.

- **Targets are harvested too**, by the same provenance: `wireguard-<if>.target` (the only thing that pulls in `wireguard-<if>.service`), `networking-scripted.target`, and upstream's additions to `network.target`.
- **Dependencies are renamed.** Every name of a harvested unit gets the `netns-<ns>-` prefix: its own, its aliases, and for a template, its instances (`isNamespaceUnitName`, `mapUnitName`). The renaming works on the derived `unitConfig` and `serviceConfig`, in every directive that names units (`unitNameDirectives`), however it was set. The high-level dependency options aren't passed again; the module only adds its own dependencies to the copied directives. The root targets upstream's units hang off become the namespace's own copies, in root's order, so each keeps its meaning: `network-pre.target` → `netns-<ns>-pre.target`, `network.target` → `netns-<ns>-network.target`, `network-online.target` → `netns-<ns>-online.target`, and `multi-user.target` → `netns-<ns>.target`. Every harvested unit is bound to `netns@<ns>.service`.
- **`NetworkNamespacePath=` is added.** Everything the upstream scripts do to the network goes through netlink (`ip`, `nft`, `wg`) and `/proc/sys/net`, which the kernel scopes to the caller's namespace, so the scripts work unchanged.
- **Hard-coded paths are redirected.** `/run/nixos/network` is bind-mounted from `/run/nixos/netns/<ns>/network`. `RuntimeDirectory=` and `StateDirectory=` entries are moved under `nixos-netns/<ns>/` and bind-mounted back to their original paths, so each namespace gets its own `/run/nftables/deletions.nft`, dhcpcd state and so on.
- **Unit flags are kept.** `restartIfChanged`, `reloadIfChanged` and the other `X-` flags are copied, so `nixos-rebuild switch` reloads the namespace's nftables in place, exactly as it does on root.
- **Drop-ins are checked.** `overrideStrategy` is copied, so the host decides between a unit file and a drop-in as the nested evaluation did. A harvested drop-in extends nothing on the host unless what it extends is renamed with it (an instance of a harvested template, or a target merged into the namespace's own: `unitsNeedingOwnFile`). An `asDropin` unit fails evaluation. For the default `asDropinIfExists`, NixOS decides when it builds the units, so a `system.checks` derivation builds the nested evaluation's unit directory and fails if a harvested unit there is a drop-in (`<unit>.d/overrides.conf`).

Because the result is plain `systemd.services` entries, you can override them like any other service:

```nix
systemd.services.netns-vpn-nftables.serviceConfig.TimeoutStartSec = "30s";
```

Though it may be simpler to configure the services directly under `systemd.services.<name>.networkNamespace`.

If upstream starts deriving another unit field from an option the module passes, evaluation fails with a conflict rather than silently producing a wrong unit.

## Generated units

For a namespace `<ns>`:

| Unit | Purpose |
|---|---|
| `netns@<ns>.service` | Creates `/run/netns/<ns>` and brings `lo` up. It's a config-independent template, so a config change never restarts the namespace |
| `netns-<ns>-sysctl.service` | Applies all of the namespace's `net.*` sysctls with `systemd-sysctl`, before interfaces come up, as `systemd-sysctl.service` does on the host |
| `veth-<pair>.service` | Creates the veth pair `networking.veths.<pair>`, after the firewall of each namespace it has an end in is loaded. Not `netns-<ns>-*`: a pair can span two namespaces |
| `netns-<ns>-move-<nic>.service` | Moves a root interface listed in `interfaces` in, after the namespace's firewall is loaded, and back to root when stopped |
| `netns-<ns>-firewall.target` | Active while the namespace's pre-network units (its firewall) are. Creator units are ordered after it. With `requireFirewall`, attached services are bound to it |
| `netns-<ns>-pre.target` | The namespace's `network-pre.target`: reached when its interfaces exist; addressing starts after it |
| `netns-<ns>-<service>.service`, `netns-<ns>-<target>.target` | Harvested upstream services (`nftables`, `network-addresses-*`, …) and targets (`wireguard-<if>`, …) |
| `netns-<ns>-sysctl-<if>.service` | Applies interface `<if>`'s sysctls whenever the interface is created, by running `systemd-sysctl` with the same `--prefix=` options as the host's udev rule (`net.ipv{4,6}.{conf,neigh}.<if>`). It exists for an interface a key names, and for every interface a known unit creates when a key has a glob in place of the interface. It follows the interface's creator unit, or the `<if>-netdev` unit NixOS creates it with |
| `netns-<ns>-network.target` | The namespace's `network.target` |
| `netns-<ns>-nsncd.service` | A per-namespace nsncd, only when the host uses nsncd |
| `netns-<ns>-online.target` | The namespace's `network-online.target`; attached services order after it |
| `netns-<ns>.target` | The namespace's `multi-user.target`: everything in it is up. Wanted by root's `multi-user.target` and by attached services |

It also writes `/etc/netns/<ns>/resolv.conf` when `nameservers` is non-empty.

**Why interfaces are ordered after the firewall explicitly.** On the host, `network-pre.target` separates the firewall (`before` it) from what configures interfaces (`after` it: `network-addresses-<if>`, dhcpcd). Interfaces themselves aren't part of that ordering. NICs appear when udev finds them, and address units wait for them through `.device` units. In a namespace, this module creates the interfaces with units, and the `.device` dependencies are replaced by dependencies on those units (creator units, see [Units follow their interface](design/how-it-works.md#services-ordering)). The veth and move units are therefore `before = netns-<ns>-pre.target`, so addressing waits for them. That puts them on the same side of the target as the firewall. systemd ordering is pairwise: two units that are both before a target can start in either order. So the veth, move and host-WireGuard units are also ordered after `netns-<ns>-firewall.target`, which is ordered after the namespace's pre-network units (`preNetworkUnits` in `lib/unit/rebuilding.nix`), meaning every harvested service upstream orders before `network-pre.target`. Going through the target keeps the backend's unit names out of the creator units' files: switch-to-configuration restarts a running unit whose file changed, which for a veth unit means recreating the pair, so a backend switch must change only the namespace's own units. That's the firewall, whichever backend loads it: `nftables`, or `firewall` for iptables. Splitting the target in two would remove the edge, but it would need `mapUnitName` to map `network-pre.target` differently for `before` and `after` dependencies.

**How a unit follows its interface.** A harvested unit built on an interface the module provides lists the interface's device unit. Those dependencies are dropped, and the unit gets three on the interface's creator unit instead:

- `PartOf=`, so it stops and restarts with the creator unit.
- The creator unit wants it, so it starts again when the creator unit starts.
- `After=`, and `ConditionPathExists=` on the creator unit's runtime directory, `/run/nixos/netns-creators/<creator unit>`. Every creator unit has this directory in its `RuntimeDirectory=`. systemd creates the directory when the creator unit starts and removes it when the creator unit stops or fails, so the directory exists exactly while the creator unit is active. If the creator unit has a start job, `After=` makes the unit wait for that job. When the unit's own job runs, the unit starts if the creator unit is active, and is skipped otherwise. systemd doesn't count a skipped unit as failed. The unit never starts the creator unit. A unit in one namespace mustn't start another namespace, and a veth unit belongs to both of its namespaces: if a bridge over veths to two other namespaces could start those veths, starting the bridge would start both namespaces. For the same reason, the unit also has `Requisite=` on `netns-<ns>-pre.target`, so it starts only while its own namespace is starting or up. A veth unit starts when either of its namespaces starts, and the units on its other end mustn't come up before their namespace has loaded its firewall.

**Why the creator unit is checked instead of required with `Requisite=`.** `Requisite=` would also keep the unit from starting the creator unit, but it fails the unit whenever the creator unit is stopped and has no start job. During a switch that recreates the creator unit, the creator unit is stopped for a moment, and two requests can start the unit in that moment:

- switch-to-configuration starts each running target and each changed unit in a request of its own, in no fixed order. The namespace's network target wants the unit, but its request doesn't start the creator unit. The request reaches the creator unit only through `netns-<ns>-pre.target`, which is still active. systemd drops a request's jobs for units that are already active, and with them the jobs those units would have pulled in.
- switch-to-configuration restarts a changed address unit after it stops the creator unit and before it starts it again. NixOS restarts address units instead of stopping and starting them (`stopIfChanged = false`).

With `Requisite=`, both requests fail the unit, and the second makes switch-to-configuration exit with an error. With the check, the unit is skipped, and the creator unit starts it once it's up. On the host, upstream's dependency on a device unit has neither problem: a start job on a device that doesn't exist yet waits for the device to appear.

**Why the check is a condition on a path.** No systemd directive checks whether another unit is active without starting it or failing: `Requires=`, `BindsTo=` and `Wants=` start the creator unit, and `Requisite=` fails. No `Condition*=` directive can name a unit either. A condition can test a path, so the creator unit exposes its state as a path, the way other units expose theirs with a runtime file. systemd's own `systemd-ask-password-console.service`, for example, has `ConditionPathExists=!/run/plymouth/pid` to run only while Plymouth isn't running. The check must also run inside PID 1, at the moment the unit's job runs, as a `Condition*=` does. An `ExecCondition=` running `systemctl is-active` would run as a separate process while the unit's job is already running. If the creator unit's start request arrived during that check, systemd would merge the creator unit's want into the running job instead of queuing another start. The check would then skip the unit, and nothing would start it again. The `veth` VM test would hit this with its bridge, whose two members come up one after the other.

On the host, NixOS gets part of this from udev: an address unit is bound to its interface's device unit and wanted by it, but other units built on an interface only stop with it. An interface's sysctls are settings of that interface too, so they get a unit of their own (`netns-<ns>-sysctl-<if>`) that follows the interface the same way. On the host, a udev rule applies them whenever the interface appears. The sysctl units run `systemd-sysctl`, the program the host applies sysctls with, with the same arguments, so a key works in a namespace the way it works on the host. A glob sets every key it matches, a key set explicitly is left out of globs, a `-` before a key ignores a failure to set it, and a key that doesn't exist is skipped.

The global unit (`netns-<ns>-sysctl`) runs before every unit that creates an interface in the namespace, for the reason the host runs `systemd-sysctl.service` before `sysinit.target`, which every ordinary unit is after. An interface starts from the `default` keys (`net.ipv4.conf.default.*`) when it's created. Writing an `all` key such as `net.ipv4.conf.all.forwarding` changes the interfaces that exist at that moment, and `default` too, but not the interfaces created later. If units created interfaces before and after the global keys were applied, an interface's value would depend on which unit ran first. With the order fixed, every created interface takes `default`'s value, the same on every boot, and its own keys are applied on top by its `netns-<ns>-sysctl-<if>` unit. Only the interfaces the kernel creates with the namespace, such as `lo`, exist before the global unit runs, like `lo` on the host. Units harvested from the nested evaluation are covered through `netns-<ns>-pre.target`: NixOS orders every unit that creates an interface after `network-pre.target`, and the global unit runs before the namespace's copy of it. The creator units aren't after the pre target, so the global unit names each of them in `Before=`.

A unit built on an interface NixOS creates inside the namespace, such as a VLAN over a bridge, follows the unit that creates that interface, the bridge's `br0-netdev`, by the same principle: it's bound to that unit and wanted by it. NixOS itself only binds the two.

Starting a unit again whenever what it's built on starts is only right for a unit that should run whenever the namespace is up. Every unit NixOS's networking modules generate is one. A service that `extraHarvest` adds might only be started on demand, so it's started this way only if starting the namespace would start it anyway. Otherwise, it only stops with what it's built on.

**Why the network target wants every address unit.** Attached services start after `netns-<ns>-online.target`, which is after `netns-<ns>-network.target`. For them to start after the namespace's addresses are set, the network target has to wait for the address units at boot, so it wants each of them, whatever creates the interface. NixOS does the same in a container; on a host, `network.target` doesn't wait for addresses.

## Attached services

A service with `networkNamespace = "<ns>"` gets `NetworkNamespacePath=`, is bound to `netns@<ns>.service`, pulls in `netns-<ns>.target` (so the namespace's firewall loads even when the service is started alone), and is ordered after `netns-<ns>-online.target`. It also sees what the namespace's services see: the `resolv.conf` and nsncd socket (see DNS below), and the per-namespace copies of every harvested service's `RuntimeDirectory=` and `StateDirectory=`. For example, `/run/dhcpcd` is bind-mounted from `/run/nixos-netns/<ns>/dhcpcd`, so `dhcpcd -U` run from an attached service talks to the namespace's dhcpcd. A directory that doesn't exist yet is skipped (`BindPaths=-…`). A `networkNamespace` that doesn't name an enabled namespace fails evaluation: the service would otherwise run on the host.

**Device units.** A per-interface daemon, such as a wired 802.1X supplicant (`networking.supplicant."eth1"`) or hostapd, requires or binds to its interface's device unit, `sys-subsystem-net-devices-<if>.device`. When the interface belongs to the namespace (a moved NIC, a veth end, or host WireGuard with `interfaceNamespace`), root's device unit never appears again after the move, so a start after it would wait for the device timeout and fail. At boot it happens to work, because the device unit is still up when the start job checks it. Since the service runs in the namespace, the dependency is on the interface as the namespace has it: the module replaces the device unit with the interface's creator unit, keeping the directive (`Requires=` the device becomes `Requires=` the creator unit), the same translation harvested units get. Requiring the creator unit starts nothing extra, because the namespace the service already pulls in starts it. One difference from a device: a creator unit only stops through a stop job, so `Requires=` it also stops the service when the interface leaves the namespace. A device that goes away doesn't stop a `Requires=` dependent.

The service's own `requires`, `after`, … can't be read to redefine them, so the module redefines the `unitConfig` keys NixOS writes them into (`Requires`, `After`, …), with `mkForce`, and only for the options that name such a device. As a result, the service's merged `requires` option still shows the device, and a raw `unitConfig.Requires` written by hand on the same service is replaced. Other names keep their host meaning. A device named only in `wantedBy`, or in a raw `unitConfig` key, isn't translated. Neither is the device dependency systemd adds by itself for a socket's `BindToDevice=`.

**`requireFirewall`** (on by default) also binds attached services to `netns-<ns>-firewall.target`, with `BindsTo=` and a direct `After=`. The target is itself bound to and ordered after the namespace's pre-network units (i.e. the firewall), so it's active exactly while the firewall is. Pulling in `netns-<ns>.target` alone fails open: if the firewall fails to start, the service starts anyway, and if the firewall stops, its `ExecStop` deletes the rules while the service keeps running. With the binding, the service doesn't start until the firewall is active, fails to start if the firewall does, and stops with it. Reloads don't propagate, so `nixos-rebuild switch` still reloads the rules without restarting attached services. Host services aren't bound to the host's firewall, which mostly guards inbound traffic. An attached service is there to be confined. That matters most when the confinement relies on rules: WireGuard declared inside `config` needs a route out through a veth or NIC, and only a rule stops traffic falling through it when `wg0` goes down.

It isn't a VPN "kill switch": it follows the firewall unit, not the tunnel or the rules themselves. It doesn't cover:

- **A failed iptables reload.** Upstream's `firewall-reload` removes the rules and exits 1, but a failed `ExecReload` leaves the unit active. nftables reloads atomically and keeps the old rules on failure.
- **Rules changed by hand** (`nft flush ruleset` in the namespace).
- **The tunnel going down.** With `interfaceNamespace`, WireGuard's routes go with its interface, so traffic has no way out. With WireGuard inside `config`, that's what a rule in `config` is for.

**Socket units** (`systemd.sockets.<s>.networkNamespace = "<ns>"`, `sockets.nix`) get `NetworkNamespacePath=` on the socket, so systemd binds the listening sockets inside the namespace. Without it, the socket would be in root, and the service would accept connections from the host even when it runs in the namespace. Like an attached service, the socket is bound to `netns@<ns>` and, with `requireFirewall`, the firewall, and it pulls in `netns-<ns>.target`. Unlike an attached service, it isn't ordered after `netns-<ns>-online.target`. Sockets start before `sockets.target`, so before `basic.target`. Harvested units that keep systemd's default dependencies (`network-addresses-*`, dhcpcd, wireguard) are after `basic.target`, so ordering a socket after them would be a cycle. The socket waits only for the namespace and its firewall, which both have `DefaultDependencies=false`. The namespace has no addresses yet at that point. A port alone binds, but a specific address needs `FreeBind=`. The service the socket activates must have the same `networkNamespace`, or evaluation fails. That's `Service=` if set, otherwise `<s>.service`, or `<s>@.service` with `Accept=`. Without the same namespace, the service would take connections in the namespace but make its own from the host.

**NixOS containers** (`containers.<c>.networkNamespaceName = "<ns>"`, `containers.nix`) are attached the same way: `container@<c>.service` becomes an attached service, and nspawn runs in the namespace. The option also sets upstream's `networkNamespace` to `/run/netns/<ns>`, so upstream's assertion against combining it with `privateNetwork` or `interfaces` applies. Upstream's option alone is a path. It only passes `--network-namespace-path` to nspawn and can't know which unit creates the namespace, the same gap `wireguard.nix` fills for `interfaceNamespace`. On its own, the container can start before `/run/netns/<ns>` exists, keeps running in an orphaned namespace when the namespace is recreated, and gets the host's DNS. That last one happens because `container@`'s `preStart` copies `/etc/resolv.conf` into the container. As an attached service, `container@<c>` sees the namespace's `resolv.conf` at `/etc/resolv.conf`, so that's the one it copies.

Without `privateNetwork`, the container shares the namespace's network stack, and its own NixOS networking runs there too. Its firewall, on by default, writes the same nftables table (`nixos-fw`) as the namespace's and replaces it, and `requireFirewall` can't tell, because the namespace's firewall unit stays active. Set `networking.firewall.enable = false` (and leave `networking.nat` off) in the container, and put the rules in the namespace's `config`. A container's own `networking.interfaces` would also act on the namespace's interfaces. That's untested.

## Moved interfaces

`interfaces = [ "eth1" ]` moves an existing root-namespace interface, typically a physical NIC, into the namespace. Its `netns-<ns>-move-eth1` unit:

- waits for root's `sys-subsystem-net-devices-eth1.device` with `Wants=`/`After=`, not `BindsTo=`: the device unit goes away as soon as the move succeeds. Since the device is only wanted, a NIC that never appears holds up the namespace's `pre` target for the device timeout, then the move fails. Root's networking isn't held up.
- runs `ip link set dev eth1 netns <ns>` after the namespace's firewall is loaded and before `netns-<ns>-pre.target`, like a veth. If the interface is already in the namespace, it does nothing.
- moves the interface back with `ip -n <ns> link set dev eth1 netns 1` when it stops, before `netns@<ns>` deletes the namespace. That way the NIC comes back even if a stray process keeps the namespace alive (see Teardown).
- has `restartIfChanged = false`, so `nixos-rebuild switch` doesn't bounce the NIC. Removing it from `interfaces` still stops the unit and moves it back.

The move unit is eth1's creator unit. On root, upstream binds the harvested `network-addresses-eth1` to eth1's `.device` unit and has the device want it; udev never sees the namespace's interfaces, so the module puts the move unit in the device's place (see [Units follow their interface](design/how-it-works.md#services-ordering)). The address unit stops with the move unit, and starts again, re-applying the addresses, whenever the move unit moves the NIC in again.

On the host, moved NICs are added to `networking.dhcpcd.denyInterfaces`, so root's dhcpcd doesn't take the interface before it's moved. Root's udev still handles the NIC up to the move, so `macAddress`, `mtu`, `wakeOnLan` and renaming `.link` files work if they're set **on the host** (`networking.interfaces.eth1.mtu`, `systemd.network.links`). The kernel keeps an interface's MAC and MTU across a move, but drops its addresses and routes. So the host's `networking.interfaces.eth1` warns if it has addresses, routes or DHCP, and the namespace's warns if it sets `macAddress`, `mtu` or `wakeOnLan` and the host doesn't.

**Wi-Fi.** The kernel refuses to move a Wi-Fi netdev with `ip link set … netns` ("The interface netns is immutable"), because the netdev's Wi-Fi state belongs to its phy, the radio. The phy moves instead, with `iw phy <phy> set netns`, and takes every netdev on it. The move unit picks the command when it runs, because only a Wi-Fi interface has a `/sys/class/net/<if>/phy80211` link. Phy names (`phy0`, …) can change between boots, so the unit reads the name through that link. The move is synchronous: the netdev is in the namespace when `iw` returns. Going back, root's sysfs doesn't show the namespace's interfaces, so the unit asks from inside the namespace (`nsenter --net`): `iw dev <if> info` prints the phy's index (`wiphy <n>`), and `iw phy#<n> set netns 1` moves it to PID 1's namespace. For a NIC, `iw dev <if> info` fails, and the unit uses `ip` as before. When a namespace is deleted, the kernel returns its phys to root, as it does physical NICs. The daemon that connects the interface is the host's wpa_supplicant, attached to the namespace (see `networking.wireless` below). Its `Requires=` on the interface's device unit becomes the move unit (see Device units under Attached services).

## WireGuard's namespace options

Upstream's `socketNamespace` names the network namespace a WireGuard interface is created in, where its UDP socket stays, and `interfaceNamespace` names the one it's moved to. Upstream doesn't order its units after either, so `wireguard.nix` does, for the namespaces the module declares:

- **Host-level WireGuard with `interfaceNamespace = "<ns>"`** is bound to `netns@<ns>`, after its firewall target, and before and wanted by its `pre` target, like a move unit. It's the interface's creator unit in `<ns>`.
- **WireGuard in `<ns>`'s `config` whose `socketNamespace` or `interfaceNamespace` names another declared namespace `<m>`** runs `ip netns exec <m>` in its harvested unit. So the unit is bound to `netns@<m>` and after it, and wanted by `netns-<m>-pre.target`, so it comes back when `<m>` starts again, as a veth pair's unit does with both of its namespaces. It isn't before `<m>`'s `pre` target, because the interface isn't in `<m>`. In `<ns>`'s `config`, `"init"` means `<ns>` itself (see Nested evaluation).

Where an interface in `config` ends up follows upstream: its `interfaceNamespace`, or else the `socketNamespace` it's created in, or else the namespace its unit runs in. When that's another declared namespace, the module warns: it tracks the interface as the creating namespace's, so the other namespace's units can't follow it. A namespace the module doesn't declare gets a warning too (see Unsupported configuration).

## Unsupported configuration

Some configuration evaluates fine but can't work in a namespace. The module handles it in one of two ways, depending on what's left of the namespace's networking (`lib/limitations.nix`):

- **Refused with an assertion** (`rejectedOf`): configuration that picks a networking stack or daemon that doesn't run in a namespace, either because it can't or because the module doesn't support it yet. Nothing runs in its place, so the namespace's interfaces or firewall wouldn't be what the configuration says, and nothing would say so at run time. A firewall that the configuration enables but that never runs is the worst case, because the namespace would look protected without being protected. These are `networking.useNetworkd`, `networking.wireguard.useNetworkd`, `networking.networkmanager`, `networking.ifstate`, `networking.wg-quick`, `networking.wireless` (wpa_supplicant and iwd), `networking.firewall.backend = "firewalld"`, `networking.vswitches` and `networking.bridges.<if>.rstp`.
- **A warning** (`unsupportedOf`): configuration of which one part is ignored, while the namespace still does what the rest says. Refusing it would block a rebuild over one setting, so a warning says what's ignored instead.

The warnings are collected in the internal `networking.namespaces.<name>.unsupported` option, which the upstream-test harness also uses to decide which upstream cases are expected not to work. The module warns about:

- **An interface that nothing creates.** Every interface the namespace's config names has to exist in the namespace: its own `networking.interfaces.<if>`, and what the interfaces it creates are built on (a VLAN's, macvlan's or ipvlan's parent, bridge and bond members, a sit's, ipip's, GRE tunnel's or FOU endpoint's `dev`). Naming an interface doesn't create it; something has to: a veth (from this namespace, or the peer of another namespace's veth), `virtual = true`, a bridge, bond, VLAN, macvlan, ipvlan, sit, ipip, GRE or WireGuard interface, a host-level WireGuard interface with `interfaceNamespace`, or a move with `interfaces`. On the host, the scripted backend waits for a missing interface's `.device` unit. In a namespace that dependency is dropped (`transformDirectiveEntry`), so the address service runs and fails with `Cannot find device`.
- **`macAddress`, `mtu` or `wakeOnLan` on an interface created in the namespace.** The scripted backend applies them through udev `.link` files.
- **`macAddress`, `mtu` or `wakeOnLan` on a moved NIC**, unless the host's `networking.interfaces.<nic>` sets them too (see Moved interfaces).
- **`systemd.network.links`, `netdevs` or `networks` defined outside the upstream networking modules**, such as a user's renaming or MTU `.link`. `.link` files need udev, and netdevs and networks need systemd-networkd. The scripted backend's own `40-<if>` `.link` entries are excluded: it writes one for every interface.
- **`networking.wlanInterfaces`** (udev rules).
- **`networking.hostName`** different from the host's. The hostname isn't per network namespace (see `networking.hostName` below).
- **`networking.hosts` or `networking.extraHosts` entries.** `/etc` isn't per network namespace, so the namespace's services read the host's `/etc/hosts`, and entries in `config` have no effect, even ones the host has too. Only definitions from outside `nixos/modules` and `nixos/lib` count. NixOS's modules add `localhost` and the hostname, and a different hostname gets its own warning. The test framework in `nixos/lib` adds the test nodes' names, which differ between the namespace and the host because the harness strips networking from the host side. Upstream test files, in `nixos/tests`, still count.
- **`networking.dhcpcd.setHostname`** on a host whose hostname dhcpcd would replace (see `networking.hostName` below).
- **A user or group the host doesn't define** that a harvested service runs as (`User=`, `Group=`, `SupplementaryGroups=`), such as dhcpcd's. Users and groups exist host-wide, the namespace's own `users.users` isn't carried over, and the module doesn't add them to the host, so the service would fail with `217/USER` until the host's configuration declares them.
- **A kernel module package the host doesn't have** (`boot.extraModulePackages`), such as AmneziaWG's. Every namespace runs on the host's kernel, so the nested evaluation uses the host's `boot.kernelPackages` (`lib/nested.nix`), and upstream picks packages built for that kernel. It adds them only in the namespace's configuration, though, and without the package the module doesn't exist on the host, so the interface can't be created.
- **A WireGuard `socketNamespace` or `interfaceNamespace` that names a namespace `networking.namespaces` doesn't declare.** Harvested units run in a mount namespace of their own, because of their `BindPaths=`, and systemd doesn't propagate their mounts back to the host. So a namespace the unit creates itself (`ip netns add` in `preSetup`, as upstream's example does) is mounted on `/run/netns/<name>` only inside the unit: elsewhere, the file is empty. `"init"` means the namespace itself (see Nested evaluation), so it never warns.
- **A WireGuard interface in `config` that ends up in another declared namespace**, through its `interfaceNamespace`, or its `socketNamespace` without an `interfaceNamespace` (see WireGuard's namespace options).

Host config that the namespace's networking comes with but the host lacks, and that may still not matter, gets an advisory warning instead (`advisoriesOf` in `lib/limitations.nix`; it doesn't make a case unsupported): **kernel modules** upstream loads at boot (`fou`, `wireguard`, conntrack helpers, …), most of which load on demand anyway, and **tools** upstream puts on `PATH` (`dhcpcd`, `nft`, `wg`, …), needed only to run them in the namespace. The module never adds either to the host itself.

Services that the namespace's configuration enables but that aren't harvested get a separate warning (see [How services are harvested](#how-services-are-harvested)). That covers the daemons that aren't refused above, such as systemd-resolved. A refused option's services, such as NetworkManager's, get the warning too.

An interface created by `networking.localCommands` can't be seen at evaluation time, so it's reported as "nothing creates it". Its address service would also race with the command.

## DNS

A process in a namespace still reaches root's resolvers through filesystem `AF_UNIX` sockets, so lookups leak through nscd, systemd-resolved or D-Bus. Attached services get the namespace's `resolv.conf` bind-mounted over `/etc/resolv.conf`. If the host runs nsncd, each namespace gets its own nsncd running inside it, with `hosts: files myhostname dns`, and attached services see its socket in place of root's. systemd-resolved's stub listener can't be reached from a namespace.

The bind mount of `/etc/netns/<ns>/resolv.conf` is what `ip netns exec` does on its own; `NetworkNamespacePath=` doesn't. nsncd's socket directory, `/run/nscd-netns/<ns>`, is created by tmpfiles at boot rather than by `RuntimeDirectory=`, so it exists before nsncd starts and stays the same directory across nsncd's restarts, which keeps the units' bind mounts of it valid. While nsncd isn't running, glibc finds no socket and resolves in-process. On NixOS only nscd loads NSS modules such as `resolve`, so in-process lookups use `dns`, which reads the namespace's `resolv.conf`.

## Upstream tests

`tests/suites/upstream` runs upstream's own NixOS VM tests with each node's networking moved into a namespace (`sut`), so this repository's tests only need to cover what it adds. A case is one `pkgs.nixosTests` entry, and its id is its attribute path there (`networking.scripted.loopback`). The cases are the upstream ones in the test catalog, `tests/catalog.json` (see [Coverage](#coverage)), exposed as `legacyPackages.<system>.upstreamTests`, nested by that path. On x86_64-linux and aarch64-linux, the systems nixpkgs' CI runs NixOS VM tests on, the `works` cases are also in `checks`, together as `upstream`, so `nix flake check` needs KVM there. They're one check so that listing `checks` doesn't evaluate every upstream test. The cases expected not to work, which can take hours, stay out of `checks`:

```console
$ nix build -L .#upstreamTests.works.networking.scripted.loopback
$ nix eval .#upstreamTests.notWorking.networking.scripted.virtual.unsupported
```

`tests/suites/upstream/harness.nix` lists the harness's rules in four stages, each building on the one before, with the machinery in `tests/suites/upstream/lib`. For each node of an upstream test, the same upstream configuration is evaluated twice, using the test's `extend`:

- **Stage 1, as the namespace:** the upstream node plus `modules/netns/lib/base.nix`'s `required` defaults (not `defaults`, so the test keeps its own firewall backend). This is passed to the module as `networking.namespaces.sut.eval`, so the framework's injected addresses come along.
- **Stage 2, as the host:** the upstream node **without its `networking.*` definitions** (`tests/suites/upstream/lib/strip-networking.nix`), as a user would write it on the host, plus this module and the host rules. Specialisations lose theirs too. Users, other services and `virtualisation.*` stay where they are, and so do the test framework's own definitions (VLAN addresses, `/etc/hosts`, the hostname). Without this, everything the namespace's networking doesn't carry over (users, kernel modules, `/etc` files, tools) would reach the host through the copy, and tests would pass for reasons a user doesn't get. The host rules:
  - `specialisations`: each specialisation's namespace is stage 1's evaluation of the same specialisation, so `switch-to-configuration` switches the namespace's networking with the rest.
  - `moveTestNics`: the node's test NICs (`virtualisation.allInterfaces`: `eth1`, `enp1s0`, …) move into the namespace. QEMU's user-mode `eth0` isn't one of them and stays in root.
  - `noHostDhcp` and `noHostFirewall`: the host brings no networking of its own (`useDHCP = false`, `firewall.enable = false`), so NixOS's defaults don't hide what the namespace's networking needs from the host (dhcpcd's user, `nixos-firewall-tool`).
  - `maskHarvested` and `aliasHarvested`: root's copy of every harvested service is masked, and the namespace copy (`netns-sut-dhcpcd`) gets the upstream name (`dhcpcd.service`) as a systemd alias. NixOS writes aliases after masks, so the alias takes the masked name's place.
  - `shellInNamespace`: the test shell (`backdoor.service`) is attached to the namespace, so every `machine.succeed()` runs in the namespace.
  - `attachServices`: the node's other services, those that aren't in a framework-only node, are attached to the namespace.
  - `adjustments`: the case's adjustments (below).

**Stage 3, the test script:** upstream's rendered script runs unchanged after a short Python preamble (`tests/suites/upstream/lib/rewrite-targets.py`), followed by the ordering-cycle check. Through the aliases, `systemctl stop network-addresses-tap0` and `wait_for_unit("dhcpcd.service")` already reach the namespace's units. The network targets can't be aliased, since root keeps its own `network.target`, so the preamble wraps `Machine._execute` and replaces the `.target` names in `unitMap` (`network.target`, `network-online.target`, …) with the namespace's. The script always writes them with the suffix, so a literal replacement can't change anything else.

Services aren't renamed in the script text because a bare service name is also a program name: rewriting `dhcpcd` turned `dhcpcd -U enp1s0` into `netns-sut-dhcpcd -U enp1s0`.

This works while upstream scripts reach harvested services only through systemd (`systemctl`, `wait_for_unit`, `require_unit_state`), as all of them do today. Anything that matches the real unit name rather than resolving the alias would miss the namespace copy and fail. For example, `journalctl -u dhcpcd` filters on the `_SYSTEMD_UNIT` field, which journald records as `netns-sut-dhcpcd.service`, and so do cgroup paths under `/sys/fs/cgroup/system.slice/`. If an upstream test starts doing that, it should fail visibly rather than pass by mistake: rewrite that one command in the preamble, or make the case a known issue with `h.knownIssue` in `tests/suites/upstream/cases.nix`.

`tests/suites/upstream/cases.nix` lists every case, like nixpkgs' `all-tests.nix`: per case, the adjustments it runs with and what's expected of it. Everything else the harness does is the same for every case; `upstreamTests.explain.<id>` shows what it amounts to for one, per node: the NICs moved into the namespace, and the services harvested into it and attached to it. An entry is one of:

- `h.works { adjust; ignoreWarnings; }`: expected to work (`works`). `ignoreWarnings` makes it `works-anyway`: a case whose test passes although the module warns, because the warnings are about configuration the test never checks. It names what the test checks and the warnings it ignores; any other warning fails evaluation. The warnings still stand for users: an entry doesn't make that configuration supported.
- `h.unsupported { adjust; warnings; }`: expected not to work, because the configuration is reported unsupported (below). `warnings` is the exact message of everything the case is reported unsupported with, from every node and its specialisations: the module's warnings and the harness's limits.
- `h.rejected { adjust; assertions; }`: expected not to work, because the module refuses the configuration with an assertion, so the test can't be evaluated. `assertions` is the exact message of every assertion the case fails, from every node and its specialisations (`failedAssertions` in `tests/suites/upstream/harness.nix`).
- `h.knownIssue { adjust; checks; reason; warnings; }`: expected not to work, for a reason the configuration can't reveal, usually something the test script does. Keep these few. `warnings`, empty by default, is the exact message of anything the case is reported unsupported with anyway, as for `h.unsupported`.
- `h.untriaged`: not worked through yet, and not run. It can cover a whole subtree (`wireguard = h.untriaged`).

The expectations are checked, not derived: evaluation fails if an `h.works` case is reported unsupported, if an `h.unsupported` or `h.knownIssue` case's warnings differ from the ones it lists, if an ignored warning is no longer given, or if an `h.rejected` case's failed assertions differ from the ones it lists. Only rejected cases collect their failed assertions, because that evaluates every NixOS assertion of every node, about as costly as the rest of the check: any other case that fails an assertion errors when it's built, which `run-set` reports as unexpected. A module change that affects a case therefore shows up as an evaluation error naming the entry to change. Evaluation also fails if `cases.nix` and the cases the catalog scan finds differ, so a new upstream test has to be added, `h.untriaged` at least. The triaged cases other than rejected ones fall in two sets; `untriaged` lists the rest, which are only in `cases`:

- **`works`**: cases expected to work (`worksIds` lists them).
- **`notWorking`**: cases expected not to work, run through `testBuildFailure`, so they build only if the test fails. Each carries its reasons in `.unsupported`. They run with a 300 s global timeout: they only need to fail, not wait out the driver's 900 s `wait_until_*` timeouts.

A rejected case is in neither set: its test can't be evaluated, and `testBuildFailure` only catches a build that fails. Its expectation is checked when its reasons are evaluated. `run-set` doesn't build it once that check holds: its reasons are the assertions its nodes fail, so building its test could only evaluate them again and error. The check is its one attempt, and its outcome is error.

What's **unsupported** is the module's `unsupported`, plus what the harness itself can't do, found from the test's configuration (stage 4, `limits` in `tests/suites/upstream/harness.nix`): test-level `defaults`, which are part of the node type and so escape the host-side stripping, and test-level `containers`, which aren't put in a namespace. No listed test has either today; the reasons make a future one fail visibly instead of pass through a leak.

Upstream nodes are changed only by **adjustments**, defined in `tests/suites/upstream/adjustments.nix`: workarounds users are told about, or infrastructure around a test's subject, never its assertions. Each has a kind (its mechanism, which decides where it applies), a description shown with coverage, and the kind's own fields. A case lists an adjustment only where, without it, the case fails or the module reports it unsupported; cases expected not to work get them too, so their reasons show only what makes them not work. The file has two sections, which set each adjustment's `internal` flag (carried into `catalog.json` and the results page):

- **User-facing**: what a user has to write too, for the same configuration. All are host requirements: dhcpcd's user and group, the `fou` kernel module, and the MTU of a NIC moved into the namespace.
- **Internal**: needed only because of how the harness runs the test, so users don't copy them. The test script runs commands from its shell attached to the namespace, which uses the host's packages: the namespace's networking tools (`dhcpcd -U`, `iptables`), and a host firewall with the namespace's backend so `nixos-firewall-tool` is installed and finds the namespace's firewall under its aliased upstream name. That shell is a service bound to the namespace's firewall, so `requireFirewall = false` keeps it running in the tests that stop the firewall (in `firewall.nix` and `nat.nix`). The host/namespace split leaves firewalld on the host without the nftables it requires there. And the harness moves only test NICs, so `eth0`, QEMU's user-mode uplink, is moved for the two tests whose nodes use it in their networking configuration. `upstreamTests.adjustments` lists, per case, the adjustments it runs with.

**Triaging a case.** Run it (`nix build -L .#upstreamTests.cases.<id>`), and for each failure take the first of these that applies:

1. **A harness artifact**, such as a leak onto the host, a missing alias, an interface the harness didn't move, or a target name: a rule in `tests/suites/upstream/harness.nix`. Rules are keyed on configuration (provenance, harvested units, test NICs), never on a test's name, and apply to every case, so check the triaged cases still pass under a new one.
2. **A gap in what the module manages** (harvested units, `net.*` sysctls, DNS, interfaces): fix the module, and test the fix in `tests/suites/netns`. The module never changes the host's other configuration (users, kernel modules, packages) on its own; that's the next rung, with a warning from the module.
3. **Configuration users must write themselves**, as the documentation tells them to: a user-facing adjustment, listed in the case's `adjust`. Or, if only this test's setup needs it (a per-case harness artifact no rule can key on), an internal one. Either changes only what a user does or infrastructure around the test's subject.
4. **Out of scope, but visible in the configuration:** a check in `lib/limitations.nix`, which users get too. Configuration that picks a networking stack or daemon that doesn't run in a namespace gets an assertion (`rejectedOf`), and the case is `h.rejected`; anything else gets a warning (`unsupportedOf`), and the case is `h.unsupported` (see Unsupported configuration).
5. **Visible only in what the test script does:** `h.knownIssue { … }`, with its reason. The reverse, a case that works although the module warns about configuration it doesn't check, is `h.works` with `ignoreWarnings`.

A test's subject is its assertions and the options whose behaviour they check. No rung edits a test script, weakens or skips an assertion, raises a timeout, changes the value of an option the test checks, or adjusts away something the README lists as unsupported. Once a test file's cases are worked through, each gets its own entry in `cases.nix` in place of `h.untriaged`. Both directions are checked: CI builds the cases expected to work, and a case expected not to work only builds if its test fails, so building those after a fix shows which ones it now makes pass.

## Running the tests

The tests come in four **suites**, each a directory of `tests/suites`, which `tests/suites/default.nix` lists: `netns`, `netns-extras` and `examples` are this repository's checks, and `upstream` is the triaged upstream cases. Each suite is split into **sets**: `eval` and `vm` for this repository's checks, and one per test file for upstream's (`nat`, `wireguard/basic`, …). CI runs a set per job, so an upstream test file whose cases would take more than 900 s together, estimated from their expectations, is split into shards that take about as long as each other (`networking/networkd-and-scripted/1`, …). `tests/sets.nix` lists every set's **cases**, each with what to build and its expectation, and the flake exposes it as `testSuites`. The rest of `tests` serves every suite: `lib` holds the helpers that the checks share, and `catalog`, `coverage` and `schemas` build the coverage data described below.

```console
$ nix run .#run-set -- upstream nat
```

The scripts in `scripts/` (`run-set`, `merge-results`, `generate-catalog`, `generate-coverage`, `build-site`) are flake apps, which CI runs too. `scripts/default.nix` packages each with the tools it uses from the nixpkgs pin, so a run doesn't depend on what the machine has installed, apart from Nix itself. Each works on the git working tree it's run in, not the flake's copy in the store: the catalog scan recognises files by the working tree's paths, and results record its commit.

`run-set` builds a set's cases (`JOBS` at a time, 2 by default), compares each outcome with what was expected, and writes the set's results (`tests/schemas/results.schema.json`). It also lists each case's steps, each passed (✓) or failed (✗): an eval check's tests (`steps` on the check, from `tests/lib/eval.nix`), or a VM test's subtests, read from the test driver's log. Each attempt builds everything but the test first (a VM test's driver, which holds its VMs; an eval check's `steps`), then the test, so its outcome says what the test did, whatever the case is expected to do: `error` if the first step failed, then `passed` or `failed`, or `skipped` if Nix refused to build a VM test for lack of KVM. A case did what was expected only if it's expected to work and passed, or expected not to work and failed. A VM or upstream case that doesn't do what was expected is built again (`RETRIES` times, 1 by default), so a flaky test doesn't fail the run; its result lists each attempt's outcome and time (`attempts`), and CI warns about it. `merge-results` merges sets' results into one file.

CI has a workflow per suite (`.github/workflows/<suite>.yml`, all through `suite.yml`): a `plan` job, a job per set, and the suite's own job. Each case is a collapsible group in its set's log, with its steps at the top. The step summary lists the sets, with their cases and steps collapsible under them, and the suite's last job uploads its merged results. On a push or pull request, a suite only runs when something it depends on changes (its workflow lists the paths); a manual run, or the monthly scheduled one, runs every suite. Otherwise its jobs are skipped, and its last job, `results-<suite>`, still reports, so it can be a required check. `catalog.json` is checked by its own workflow.

## Coverage

`tests/catalog.json` catalogs every test case that counts toward coverage, with the options its configuration sets and, for the cases that are run, its expectation, with the reasons if it's expected not to work (`tests/schemas/catalog.schema.json`). It's committed, and `nix run .#generate-catalog` regenerates it; CI fails if the committed file differs, so rerun it after changing the nixpkgs pin, `tests/suites/upstream/cases.nix`, `tests/suites/upstream/adjustments.nix`, this repository's checks, or anything that changes why cases are expected not to work (the module's unsupported checks, the harness). The expectations are evaluated, one process per triaged case; a run's results only record what happened, and `run-set` fails a case whose evaluated expectation `catalog.json` records differently. A case's id is its type and name: `upstream/<nixosTests attribute path>`, `vm/<check>` or `eval/<check>`.

- **Upstream cases** are the `pkgs.nixosTests` tests below the attributes `tests/suites/upstream/cases.nix` lists at its top level, each of which must have an entry there, so a nixpkgs bump that adds one fails generation until it's listed. Tests without nodes (a variant's placeholder) aren't cases, and of tests run per kernel, only the `linux-latest` variant is kept. Each lists the adjustments it runs with. Scanning them evaluates each test at the test level (not NixOS), one process per attribute: a test can fail in a way Nix can't catch, which ends the process.
- **This repository's cases** are the checks of the suites in `tests/suites/default.nix` other than `upstream`. An eval check is one case, with its pieces as its `files`. Only each group's `module` counts: a `badModule` is configuration expected to be rejected, which doesn't show that anything works.

`tests/catalog/scan.nix` finds the options **without evaluating NixOS**. It calls each node module itself (with `lib`, `pkgs` and the node's lazy `config`, but throwing stubs for `nodes`), and walks the attribute set it returns against the options tree. At an option it records the option and doesn't force the value, which may read anything. It looks inside a value only where the option's type has sub-options (submodules, attribute sets and lists of them, nested NixOS configurations), and through `mkIf`/`mkMerge`/`mkOverride`/`mkOrder`. Options are written in the manual's notation (`<name>`, `*`). Two scopes are recorded:

- **`namespace`:** `networking.*` options in a namespace's configuration. For an upstream case that's its nodes' own definitions, since every node's networking goes into a namespace (the test framework's are left out). For this repository's cases it's the value of `networking.namespaces.<name>.config`: a `deferredModule` has no sub-options, so the walker treats this repository's `deferredModule` options as a NixOS configuration of their own.
- **`module`:** options only this repository declares, under `modules/`. Not options it merely extends with a sub-option, such as `systemd.services`: `systemd.services.<name>.networkNamespace` is recorded, `systemd.services` isn't.

An upstream case's **adjustments aren't scanned**: the options they set (host configuration, or a setting of the namespace such as `requireFirewall`) don't count toward coverage, because they're what a user does or infrastructure around the test, not what the test checks. The case's own options are credited together with its adjustments, which coverage lists next to it.

The host's own networking isn't recorded: it's plain NixOS, which this module doesn't change.

What the scan misses:

- **`coercedTo` shorthands:** `networking.defaultGateway = "10.0.0.1"` records `networking.defaultGateway`, not `.address`. Telling the shorthand from the submodule means forcing the value.
- **Values:** `useNetworkd = true` and `= false` record the same option.
- **Structure that throws:** a module whose attribute names depend on `nodes` loses that subtree. The generator prints these as warnings; there are none at the current pin.

`nix run .#generate-coverage -- <out.json> [<results.json>...]` joins `catalog.json` with each suite's latest results into `coverage.json` (`tests/schemas/coverage.schema.json`), indexed by option. It lists every option in each scope that users see (visible, not internal), with the files declaring it and the cases that set it, so an option no case sets has none. The `namespace` scope is a plain NixOS system's `networking.*`, as a namespace's nested evaluation sees it; `module` is what `module` means above (`scopeOptions` in `scan.nix`). A suite runs as a whole at one commit, but only when something it depends on changed, so suites' latest results can come from different commits: `coverage.json` records each suite's commits under `suites`, and each case the suite whose results it comes from. A case keeps what `catalog.json` says about it, minus its options, plus its result if a suite has one: an untriaged case, or one whose suite has no results, has no outcome. An option a case sets outside the index, such as an internal one, is left out with a warning. The results are validated against `results.schema.json` first.

CI regenerates `coverage.json` whenever a suite's workflow finishes on `main` (`.github/workflows/coverage.yml`), and commits it to the `coverage-data` branch, which holds only that file, when it changed: the branch's history is the coverage's. It's also uploaded as the `coverage` artifact. Each suite's results are the newest `results-<suite>` artifact on `main`, so a suite that was skipped keeps its last results. Artifacts expire after 90 days, which the monthly run of every suite stays within. Results that don't match the current `results.schema.json`, from before a change to it, are left out with a warning until the suite runs again.

## Limitations

This section explains, from the implementation, why each entry in the README's [supported options](../README.md#supported-options) table is marked the way it is. Limitations fall into three groups:

- **Won't be supported** (❌). The limitation follows from the design (unmodified upstream modules, no copied upstream code, no patches) or from how the kernel and systemd work. Lifting it here would mean reimplementing upstream, so the fix belongs in nixpkgs, if anywhere.
- **Untested** (🧪). It fits the design and needs no more code here. Nothing has checked that it works yet, and the notes say what could still go wrong.
- **Planned** (🚧). It fits the design, but needs code in this module or a known fix first.

### What harvesting leaves behind

Most limitations come from one fact: **only `systemd.services` crosses from the nested evaluation to the host**. Everything else that upstream modules define in the nested evaluation is evaluated and then thrown away:

| Nested option | Used by upstream for | Effect in a namespace |
|---|---|---|
| `systemd.network.links` | `macAddress`, `mtu`, `wakeOnLan` (applied by udev's `net_setup_link`) | Dropped |
| `systemd.network.*`, `systemd.sockets`, `systemd.timers`, `systemd.paths` | the networkd backend, socket-activated daemons | Dropped |
| `services.udev.*` | `SYSTEMD_WANTS` rules for `network-addresses-*`, the `tun` tag, Wi-Fi interface rules | Dropped |
| `environment.etc` | `/etc/hosts`, `/etc/dhcpcd.exit-hook`, `/etc/nscd.conf`, … | Dropped; services see the host's `/etc` |
| `users.users`, `users.groups` | `dhcpcd`'s `User=`/`Group=` | Dropped; the host must define them. A missing one is reported as unsupported (see Unsupported configuration) |
| `boot.kernelModules` | `wireguard`, `fou`, `tun`, `sit`, `gre`, `bonding`, `nf_nat_ftp` | Dropped; most of these modules autoload when netlink first asks for them, `fou` and conntrack helpers don't. Those the host doesn't load get an advisory warning |
| `boot.extraModprobeConfig` | `bonding`'s `max_bonds=0`, conntrack helper autoloading | Dropped: module options are host-wide |
| `environment.systemPackages` | `dhcpcd`, `nft`, `wg`, `iptables` | Dropped; those the host lacks get an advisory warning |
| `boot.kernel.sysctl` (non-`net.*`) | — | Dropped on purpose: only `net.*` is per namespace |

**Every unit name a harvested unit lists is mapped in one place**, `transformDirectiveEntry` in `lib/unit/directives.nix`. The result depends on two things: what the name refers to, and the relation it's listed in. `kindOf` sorts a name into one of six kinds: one of the root targets the namespace has its own copy of, one of the namespace's own units (a harvested unit, an alias of one, or an instance of a harvested template), an interface's device unit, `/dev/net/tun`, a unit only the host has, or any other host unit. The relation is the directive (`After=`, `Requires=`, ...) or the option (`wantedBy`, `requiredBy`, `upheldBy`) that lists the name. `mapDirectives` applies `transformDirectiveEntry` to the directives in a unit's `unitConfig` and `serviceConfig`, and `mapPulledInBy` applies it to each of the three options. The evaluation checks for names the module can't map (`missingRequired`, `pulledInByHostUnits`) go by the same kinds.

`mapUnitName` renames only four root targets (`network-pre`, `network`, `network-online`, `multi-user`) and the harvested services and targets. **Every other unit name a harvested service refers to keeps its root-namespace meaning on the host**: `sysinit.target`, `systemd-modules-load.service`, `mstpd.service`, and so on. A unit that the host's config enables and the nested evaluation's doesn't is the exception (`hostOnlyUnits`): upstream's system doesn't have it, so the reference means nothing there. In the directives that do nothing for a missing unit (`toleratesMissingUnits`), it's dropped; in the others (`Requires=`, `Requisite=`, `BindsTo=`, and `Sockets=` and `Slice=`, which systemd doesn't document either way), it fails evaluation. That's how dhcpcd loses its `Wants=`/`After=` on `resolvconf.service`, which the nested evaluation turns off. The options that name the units that start a unit (`wantedBy`, `requiredBy`, `upheldBy`) are the exception (`transformDirectiveEntry`). A harvested unit is bound to `netns@<ns>`, so a host unit named there would bring up the namespace. Such an entry becomes `netns-<ns>.target`. For example, the iptables firewall's `firewall.service` is `wantedBy = [ "sysinit.target" ]`, so in a namespace, it starts with `netns-<ns>.target`, as the nftables firewall does, instead of creating the namespace during the host's early boot. An entry naming a host unit that isn't a target gets the same treatment and a warning, since "start with that host service" has no counterpart in a namespace. An entry naming a unit only the host has gets the same treatment too, instead of being dropped as it is from a directive: the unit was meant to be started, so it still starts once the namespace is up.

**An interface's device unit is dropped** (`netDevice`, `tunDevice`). udev never reports an interface inside a namespace, so on the host, the device unit stands for a host interface of the same name, or for nothing. Keeping the dependency would let host device events start or stop the namespace's units: a VPN client on the host with its own `tun0` would start the namespace's `tun0` unit. In `wantedBy`, `netns-<ns>-network.target` takes the device unit's place, so the unit still starts with the namespace. `dev-net-tun.device`, which tun/tap units wait for on a host, is dropped for the same reason. A unit built on an interface the module provides follows the interface's creator unit instead (see [How a unit follows its interface](#generated-units)).

`BindPaths=` only changes what the service's own processes see. **Anything PID 1 reads on the service's behalf** sees the host's paths. `PIDFile=` under a redirected `RuntimeDirectory=` is rewritten to the per-namespace path (dhcpcd's `/run/dhcpcd/pid` becomes `/run/nixos-netns/<ns>/dhcpcd/pid`); other settings such as `ConditionPathExists=` aren't.

**Scripts and specifiers aren't renamed.** The module renames units in unit files, not in programs. A script that runs `systemctl reload foo.service` asks the host's systemd for `foo.service` when it runs. If `foo` is harvested, that's the host's unit of that name, or none, not the namespace's `netns-<ns>-foo.service`. Evaluation warns when a harvested service's scripts or `Exec*` settings name a renamed unit (`scriptReferences`): one of the namespace's own units, or one of the root targets it has its own copy of, such as `network-online.target`. It can't see names built when the script runs, such as `"network-addresses-$i"`, or programs other than the scripts NixOS built. A name that isn't renamed means the host's unit, as upstream meant, so it doesn't warn: the scripted bridges check the host's `libvirtd.service`. The specifiers `%n`, `%N`, `%p` and `%P` expand to a unit's own name, so in a harvested unit, they expand to the renamed one. `%i`, `%I`, `%j` and `%J` are unaffected. None of the harvested upstream modules use specifiers.

Several of the 🧪 and 🚧 entries below are these general gaps showing up in a particular module.

### Won't be supported

#### `networking.interfaces.<n>.macAddress`, `.mtu`, `.wakeOnLan`

In the scripted backend, upstream doesn't set these with `ip link`. `network-interfaces-scripted.nix` turns them into `systemd.network.links."40-<if>"` entries, which become `.link` files that udev's `net_setup_link` builtin applies when an interface appears. That fails twice in a namespace:

1. `systemd.network.links` isn't harvested, so the `.link` files are never installed.
2. Even if they were, udev runs in the root namespace. The kernel sends a network device's uevents only to listeners in that device's own namespace, so root's udev never sees interfaces created inside one.

Supporting these here would mean translating `.link` semantics into `ip link set` commands, which is reimplementing upstream. The fix belongs upstream: the scripted backend could apply MTU and MAC itself. Until then, use `networking.localCommands` (`ip link set dev <if> mtu …`). For a physical NIC moved in with `interfaces`, set all three on the host instead, where root's udev applies them before the move (see [Moved interfaces](#moved-interfaces)).

Veths are different: this module creates them itself, so their MAC and MTU are a 🚧 entry below.

#### `networking.bridges.<n>.rstp`

RSTP needs `mstpd.service`, a daemon from `services/networking/mstpd.nix`, which isn't on the harvest list. Upstream refers to it by name in `bindsTo`/`partOf`/`after`, and `mapUnitName` doesn't rename it, so the namespace's bridge unit would bind to the **host's** `mstpd`, which manages root's bridges, or fail if the host doesn't run one. mstpd is a single system-wide daemon with a control socket and no notion of namespaces. Supporting it would take a per-namespace mstpd, which goes beyond harvesting upstream's oneshot scripts. The bridge script also enables STP by writing `/sys/class/net/<br>/bridge/stp_state` (see the sysfs question under bridges below).

#### `networking.vswitches`

Open vSwitch is a pair of daemons (`ovsdb-server`, `ovs-vswitchd`) with a database under `/var/lib/openvswitch` and control sockets under `/run/openvswitch`. Upstream's `<n>-netdev` service binds to `ovs-vswitchd.service` and drives it with `ovs-vsctl`. A namespace would need its own OVS instance, with its own database, sockets and module wiring, and that's a daemon port, not a harvest. OVS handles namespaces its own way (internal ports can be moved into one), which can be used from the host.

#### `networking.hostName`

The hostname belongs to the UTS namespace, not the network namespace. `NetworkNamespacePath=` only joins the network namespace, so attached services see the host's hostname. The nested evaluation sets `networking.hostName` to the host's value with `mkDefault` only so that upstream assertions pass. A separate hostname for attached services is a systemd setting (`ProtectHostname=`, or a UTS namespace) and outside this module's scope.

The same sharing goes the other way. `networking.dhcpcd.setHostname`, which is on by default, has dhcpcd set the hostname from its lease, through hostnamed in root, if the current hostname is `""`, `localhost` or `nixos`. In a namespace that is the **host's** hostname. The module warns when the namespace runs dhcpcd with `setHostname` and the host's `networking.hostName` is one of those values.

#### `networking.useNetworkd`, `systemd.network.*`, `networking.networkmanager`, and `services.resolved` inside `config`

With `useNetworkd = true`, upstream swaps the scripted backend for `network-interfaces-systemd.nix`, which **generates no services**. It generates `systemd.network.{netdevs,networks}` config for a daemon to read. Nothing gets harvested, and the config is dropped (see the table above).

Running another copy of systemd-networkd, systemd-resolved or NetworkManager inside a namespace isn't something this module can do by harvesting. Each one:

- is a single system daemon that owns a fixed D-Bus name (`org.freedesktop.network1`, `org.freedesktop.resolve1`, `org.freedesktop.NetworkManager`) on the one system bus, so a second copy can't register,
- keeps its state and sockets at fixed paths (`/run/systemd/netif`, `/run/systemd/resolve`, …) that its CLI tools and NSS modules also hard-code,
- reads its config from a fixed `/etc` path that the host's own instance also uses.

The scripted backend works because it's a set of oneshot scripts that only talk to the kernel. That property is what this module depends on, and these daemons don't have it.

#### Any other `services.*` or `systemd.services.*` inside `config`

This is a design choice. A service is harvested only if an upstream networking file in `harvestFiles` defines it (or it matches `extraHarvest`). An application service such as openssh pulls in config that is all dropped (users, `/etc` files, tmpfiles, sockets), so moving it alone would produce a broken unit. The `dropped` check compares against the baseline evaluation and warns about it. The intended model is that applications run on the host and join the namespace with `systemd.services.<name>.networkNamespace`. That keeps their users, `/etc` and state where NixOS already puts them.

#### `<service>.openFirewall` on the host

`openFirewall = true` in a service module appends to the **host's** `networking.firewall.allowed*Ports`. The service's `networkNamespace` is set on `systemd.services.<name>`, which the service module doesn't see. Redirecting the ports would mean finding which of the host firewall's definitions came from which service module and rewriting them, which amounts to patching other modules. Upstream could fix it by making `openFirewall` aware of `networkNamespace`. Until then, put the ports in the namespace's `config.networking.firewall`.

#### Teardown

The kernel keeps a network namespace alive while anything still refers to it: a process, an open `/proc/<pid>/ns/net` file descriptor, or a bind mount. `netns@<ns>`'s `ExecStop` (`ip netns delete`) only removes the `/run/netns/<ns>` bind mount. Attached services and harvested services are `bindsTo` that unit, so systemd stops them, but a stray `ip netns exec` shell, or a process that joined the namespace outside systemd, keeps it alive.

Virtual interfaces (veths, WireGuard, tun) are destroyed with the namespace. **Physical** devices go back to the root namespace when the namespace is destroyed. Those are kernel semantics. A NIC moved in with `interfaces` is also moved back explicitly when its move unit stops, so it comes back even while a stray process keeps the namespace alive.

#### Evaluation cost

Each namespace is a full `eval-config.nix` run, plus one shared baseline evaluation used for the warning. That's inherent to reusing upstream modules unchanged: the only way to get upstream's option types, defaults and implementations is to evaluate them. Upstream refactors that make the networking modules evaluable per namespace without a full NixOS evaluation would remove the cost. This module can't do that without copying them.

### Untested

#### `networking.bridges`

Bridges, like VLANs, bonds, macvlans, ipvlans and tunnels, are created by `ip link add` scripts. Netlink resolves interface names in the caller's namespace, so **parent, member and underlay interfaces must already be in the same namespace**. A macvlan on a root-namespace NIC (create in root, then move) isn't supported. Move the NIC itself in with `interfaces` instead. For a tunnel whose underlay lives in root, put the endpoint on a veth. Upstream's VM tests run VLANs, bonds, macvlans, ipvlans and GRE, sit, ipip and FOU tunnels this way, and they pass. They also show that `/sys/class/net` inside the harvested units lists the namespace's interfaces, which the bond script waits on.

Bridges are the exception. In the VM tests, only bridges without members have run (`naughtyInterfaceNames`), and one problem is known:

- The bridge script saves its member list to `/run/<br>.interfaces`. That path is hard-coded, not under `/run/nixos/network` or a `RuntimeDirectory=`, so it isn't redirected. A bridge with the same name on the host or in another namespace overwrites the same file, and `reload` then detaches the wrong members.

Bonds also depend on `options bonding max_bonds=0`, which is dropped. If the bonding module first loads because of a namespace, root gets a stray `bond0`.

#### Host: `networking.useNetworkd`, `networking.networkmanager`

The namespace side doesn't depend on the host's backend. The host end of a veth is an ordinary root-namespace interface, created `before = network-pre.target`, so networkd should match it like any other `.network` file. NetworkManager might try to manage it. Neither has been run.

### Planned

#### `networking.wg-quick.interfaces`

`services/networking/wg-quick.nix` isn't in `harvestFiles`, so the module refuses `networking.wg-quick.interfaces` (see Unsupported configuration). Adding the file is one line. The `dns` option is the hard part: wg-quick calls `resolvconf` (openresolv is on its `path`), which writes to `/run/resolvconf` and `/etc/resolv.conf`. Neither is redirected unless the namespace also sets `nameservers`, so a harvested wg-quick could **rewrite the host's DNS**. Before wg-quick can be enabled, its `dns` needs to feed the namespace's `resolv.conf`, or be rejected.

#### `networking.hosts`, `networking.extraHosts`

In the nested evaluation these only build `environment.etc.hosts`, which isn't harvested. Attached services and the per-namespace nsncd see the host's `/etc/hosts`. The fix follows `resolv.conf`: write `/etc/netns/<ns>/hosts` and bind-mount it read-only into attached services and `netns-<ns>-nsncd`. That also matches the `/etc/netns/<ns>/` convention of `ip netns exec`.

#### `networking.useDHCP`, `networking.interfaces.<n>.useDHCP`

`dhcpcd.nix` is harvested, and its `RuntimeDirectory=`/`StateDirectory=` are moved per namespace. In upstream's VM tests, dhcpcd gets DHCPv4 leases and IPv6 addresses on moved NICs, and `dhcpcd -U` from an attached service reaches the namespace's dhcpcd (`dhcpDefault`, `dhcpReadGroup`, `macvlan`). A few pieces are still missing:

- **DNS:** dhcpcd's hooks publish nameservers through `resolvconf`. The call fails in the namespace (the VM tests log `Cannot write to /run/resolvconf/lock`), which also keeps them out of the host's `resolv.conf`. The namespace's `resolv.conf` is generated statically from `networking.nameservers`, so nameservers learned over DHCP are never used (`dhcpSimple`).
- **`User=dhcpcd`:** the user comes from `users.users` in the nested evaluation, which isn't harvested. It exists only if the host enables DHCP too, or declares it (the module reports it unsupported otherwise). The upstream VM tests run on a host without DHCP, with the user declared (`host-users` in `tests/suites/upstream/adjustments.nix`). For `dhcpcd -U` on the host, `dhcpcd` must also be in its `environment.systemPackages`.
- `/etc/dhcpcd.exit-hook` (`networking.dhcpcd.runHook`) is the host's file.

#### `networking.ifstate`

`services/networking/ifstate.nix` isn't on the harvest list. Its service also runs `udevadm settle` first, which waits on root's udev queue, a queue that never contains the namespace's interfaces. It needs to be checked before it's added.

#### `networking.wireless`, `networking.wireless.iwd`

In a namespace's `config`, these are refused. A Wi-Fi interface can be moved in (see Wi-Fi under Moved interfaces), and the host's own wpa_supplicant connects it as an attached service (`systemd.services.wpa_supplicant-<if>.networkNamespace`). The host's config file, user, D-Bus name and `/run/wpa_supplicant` already exist for that one instance, so nothing has to be moved per namespace. The host has to list the interface in `networking.wireless.interfaces`: auto-detection waits with `udevadm monitor` and restarts through a udev rule, and root's udev never sees the namespace's interfaces.

Harvesting `wpa_supplicant.nix` instead would take code specific to it: a per-namespace `/etc/wpa_supplicant`, a rewrite of the `/run/wpa_supplicant` path it hard-codes in `RootDirectory=`, `BindPaths=` and its control socket, and handling for its single D-Bus name. iwd can't run in a namespace at all. It's controlled only over D-Bus, where `net.connman.iwd` allows one instance, its unit is packaged (`systemd.packages`) so it can't be renamed, and it relies on a `.link` file, which needs udev.

#### Host: `services.nscd.enableNsncd = false`

The per-namespace resolver (`netns-<ns>-nsncd`) is only generated when `useNsncd` is true. With glibc's nscd, attached services keep the host's `/run/nscd/socket`, so lookups resolve in root, with root's DNS, and land in a cache shared across namespaces. Doing the same for glibc nscd means a per-namespace instance with its own `/etc/nscd.conf` and its persistent cache under `/var/db/nscd` redirected.

#### Host: podman, `virtualisation.oci-containers`, QEMU taps

Each has its own way to join a namespace: podman's `--network=ns:/run/netns/<ns>`, `extraOptions` for oci-containers, and for QEMU a tap declared with `networking.interfaces.<tap>.virtual` inside `config` plus a QEMU service with `networkNamespace`. These can mostly be done by hand already, but none of them has been tested, and there are no options for them.

#### MAC and MTU on veths

The pair unit's script runs only `ip link add name <if> [netns <ns>] type veth peer name <peer> [netns <ns>]`. Adding a MAC address and an MTU to the ends of `networking.veths.<pair>` means extending that command. Unlike `networking.interfaces.<n>.mtu` (won't be supported, above), this is this module's own code.

#### Adopting a namespace created outside NixOS

`netns@`'s start script already reuses an existing `/run/netns/<ns>` mount. But its `ExecStop` deletes the namespace, and the harvested services assume they own its config. An `external` mode would skip `ExecStop` and leave creation to whoever made the namespace.
