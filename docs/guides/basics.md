# Basics

This guide sets up a first namespace and shows how to configure it. 

A namespace is configured with the same options as a host's networking: `networking.interfaces`, `networking.firewall`, `networking.nat`, `networking.nameservers` and so on. This guide doesn't explain those options. If you haven't used them, read the [networking chapter of the NixOS manual](https://nixos.org/manual/nixos/stable/#sec-networking) first, and look options up in the [NixOS option search](https://search.nixos.org/options?query=networking).

NixOS has two ways to apply these options: scripted networking, its default, and systemd-networkd (`networking.useNetworkd = true`). A namespace always uses scripted networking, so examples written for systemd-networkd, such as `systemd.network.networks`, don't apply inside a namespace configured by our modules. The host can still use either.

## Your First Namespace

The configuration below creates a namespace named `app` and runs nginx inside it. The namespace is linked to the host by a veth pair, which is a pair of interfaces where traffic sent into one comes out of the other.

```nix
# The veth pair, named vapp: one end on the host, one end in the namespace app.
# Both ends' interfaces are named ve-vapp by default.
networking.veths.vapp = {
  _host.config.ipv4.addresses = [ { address = "10.250.0.1"; prefixLength = 30; } ];
  "app".config.ipv4.addresses = [ { address = "10.250.0.2"; prefixLength = 30; } ];
};

networking.namespaces."app".config = {
  # The namespace's own firewall, separate from the host's.
  networking.firewall.allowedTCPPorts = [ 80 ];
};

# nginx is configured on the host as usual, and runs in the namespace.
services.nginx.enable = true;
systemd.services.nginx.networkNamespace = "app";
```

After `nixos-rebuild switch`, the host reaches nginx at `http://10.250.0.2`.

The example puts settings in three places. Each place has its own job:

| Place | What goes there |
|---|---|
| `networking.namespaces.<name>.config` | The namespace's own networking, written as you would write it for a host. |
| `networking.namespaces.<name>` | What the host does to the namespace as a whole. |
| The host's own options | Whatever connects the host and the namespace, and the services that run in it. |

`config` takes all of NixOS's options, but only its networking is applied. A service such as nginx is always configured on the host, and `systemd.services.<name>.networkNamespace` runs it in the namespace. The service then starts once the namespace is online, and looks names up with the namespace's nameservers.

Each end of a veth has its own `config`, which takes the same settings as `networking.interfaces.<name>`. The settings of the end in `app` could also go in the namespace's `config`, as `networking.interfaces.ve-vapp`. Both mean the same.

### Checking the namespace

The namespace is a regular Linux network namespace, so `ip` can show what's in it:

```console
$ ip netns list
$ sudo ip netns exec app ip addr
$ sudo ip netns exec app ip route
```

On the host, systemd runs the units that set the namespace up. `netns@app.service` creates the namespace, and every other unit of the namespace stops when it stops. The namespace's networking units have the same names as on a host, with the prefix `netns-app-`. For example, the unit that sets the address of `ve-vapp` is `netns-app-network-addresses-ve-vapp.service`, and the namespace's firewall is `netns-app-nftables.service`. The namespace also has its own copies of the network targets: `netns-app-network.target`, `netns-app-online.target`, and `netns-app.target` for the whole namespace being up.

```console
$ systemctl list-units 'netns@app.service' 'netns-app*' 'veth-vapp.service'
$ journalctl -u netns-app-nftables.service
```

## Interfaces

A namespace starts with only a loopback interface. You can add interfaces to it in these ways:

### Veth pairs

A veth pair is two interfaces linked to each other: traffic sent into one end comes out of the other. Each end is on the host or in a namespace, so a pair links two of them. `networking.veths.<pair>` declares a pair, with two attributes, `networking.veths.<pair>.<end>`, for each end. `<end>` is either `_host` for an end on host, or a namespace's name. Each end's `config` configures its interface (the same settings as `networking.interfaces.<name>`).

The pair below links the namespaces `app` and `db`. Both ends are named `ve-backend`, after the pair:

```nix
networking.veths.backend = {
  app.config = {
    ipv4.addresses = [ { address = "10.251.0.1"; prefixLength = 30; } ];
  };
  db.config = {
    ipv4.addresses = [ { address = "10.251.0.2"; prefixLength = 30; } ];
  };
};
```

### Host interfaces

A host interface, such as a physical NIC, can be moved into a namespace. `networking.namespaces.<name>.interfaces` lists the interfaces to move. Each one moves in when the namespace starts, and moves back to the host when the namespace stops.

The kernel keeps an interface's MAC address and MTU when the interface moves, so those are set in the host's configuration. The kernel drops everything else, such as addresses and routes, so those are set in the namespace's `config`:

```nix
networking.namespaces.app = {
  interfaces = [ "eth1" ];
  config.networking.interfaces.eth1.ipv4.addresses = [ { address = "192.168.5.2"; prefixLength = 24; } ];
};
# Set on the host, and kept when eth1 moves.
networking.interfaces.eth1.mtu = 9000;
```

#### Wi-Fi

A Wi-Fi interface is moved with the same option. The kernel can't move a Wi-Fi interface by itself, so the module moves the radio that the interface belongs to. Every interface on that radio moves with it. The radio's driver has to support moving between namespaces. If it doesn't, the unit that moves the interface fails.

A Wi-Fi interface also needs wpa_supplicant to connect to a network. wpa_supplicant can't run from the namespace's `config`, so you should run the host's wpa_supplicant (`networking.wireless`) and attach its service to the namespace. The host's configuration has to name the interface in `networking.wireless.interfaces`. Without that, wpa_supplicant looks for Wi-Fi interfaces by itself, so it could take the interface before the move or miss it after:

```nix
networking.namespaces.uplink = {
  interfaces = [ "wlan0" ];
  config.networking.interfaces.wlan0.useDHCP = true;
};
# On the host: wpa_supplicant for wlan0, run in the namespace.
networking.wireless = {
  enable = true;
  interfaces = [ "wlan0" ];
  networks."my-network".pskRaw = "...";
};
systemd.services.wpa_supplicant-wlan0.networkNamespace = "uplink";
```

The host runs a single wpa_supplicant, so only one namespace at a time can have Wi-Fi. iwd isn't supported.

### Interfaces created in `config`

An interface that NixOS creates, such as a VLAN, bond, bridge, macvlan, tunnel or tun/tap device, is created inside the namespace when it's declared in the namespace's `config`. The interfaces it's built on must be in the same namespace: veth ends, moved interfaces, or other interfaces created there.

**A VLAN** splits one interface into several networks by tagging its traffic. The VLAN below runs on `eth1`, so `eth1` is moved into the namespace too:

```nix
networking.namespaces.app = {
  interfaces = [ "eth1" ];
  # VLAN 10 on eth1, which is in the namespace.
  config.networking.vlans.vlan10 = { id = 10; interface = "eth1"; };
};
```

**A bridge** joins interfaces into one network, as a switch does. In the example below, the namespace `lan` bridges a veth end from `app` and one from `db`, so `app` and `db` are on one network and reach each other directly. Each pair's end in `lan` has no settings of its own, because it's a member of the bridge:

```nix
networking.namespaces.app = { };
networking.namespaces.db = { };
networking.veths.app-lan = {
  app.config.ipv4.addresses = [ { address = "10.252.0.2"; prefixLength = 24; } ];
  lan = { };
};
networking.veths.db-lan = {
  db.config.ipv4.addresses = [ { address = "10.252.0.3"; prefixLength = 24; } ];
  lan = { };
};
# The ends in lan are named ve-app-lan and ve-db-lan, after their pairs.
networking.namespaces.lan.config.networking.bridges.br0.interfaces = [ "ve-app-lan" "ve-db-lan" ];
```

**A tun device** is an interface that a program sends and receives packets through, such as a userspace VPN. `virtual = true` creates the device when the namespace starts, so the program doesn't have to. `virtualOwner` lets a user other than root open it. The user has to be declared in the host's configuration, because users from a namespace's `config` aren't created:

```nix
networking.namespaces.app.config.networking.interfaces.tun0 = {
  virtual = true;
  virtualType = "tun";
  # A service attached to app that runs as vpn can open tun0.
  virtualOwner = "vpn";
};
users.users.vpn = { isSystemUser = true; group = "vpn"; };
users.groups.vpn = { };
```

### WireGuard

A WireGuard interface has two parts that can be in different places. The interface carries the traffic that goes into the tunnel. Its UDP socket sends and receives the tunnel's encrypted traffic. A WireGuard interface in a namespace's `config`, with no other settings, has both parts in the namespace, like any interface created in `config`.

**With its socket on the host**, the interface is declared in the host's configuration, and `interfaceNamespace` names the namespace it's moved to. The namespace's traffic then goes into the tunnel, and the encrypted traffic leaves from the host ([wireguard.com/netns](https://www.wireguard.com/netns/)). This is how a namespace sends all of its traffic through a VPN, as the [VPN Tunnel](vpn-tunnel.md) guide shows:

```nix
networking.wireguard.interfaces.wg0 = {
  interfaceNamespace = "app";
  ips = [ "10.64.1.2/32" ];
  privateKeyFile = "/secrets/wg0.key";
  peers = [ { publicKey = "…"; endpoint = "1.2.3.4:51820"; allowedIPs = [ "0.0.0.0/0" ]; } ];
};
```

**With its socket in another namespace**, the interface is declared in the namespace's `config`, and `socketNamespace` names the other namespace. The encrypted traffic then leaves through the other namespace instead of the host. This is useful when another namespace holds the physical NIC. In the example below, `app`'s traffic goes into `wg0`, and `wg0`'s encrypted traffic leaves through `uplink`, which holds `eth1`:

```nix
networking.namespaces.uplink.interfaces = [ "eth1" ];
networking.namespaces.app.config.networking.wireguard.interfaces.wg0 = {
  # wg0 is created in uplink, where its socket stays, and then moved into app.
  socketNamespace = "uplink";
  # Inside app's config, "init" means app itself.
  interfaceNamespace = "init";
  # ips, privateKeyFile and peers, as in the example above
};
```

## Starting and stopping

**At boot**, `multi-user.target` brings the namespace up. The namespace's firewall is loaded first, so that no interface is ever up without the firewall's rules. Then the namespace's interfaces are created or moved in, and then their addresses and routes are set. Once that's done, `netns-app-online.target` is reached.

**An attached service**, such as nginx in the example, starts once `netns-app-online.target` is reached. Starting the service by hand also brings the namespace up. The service stops when the namespace stops. By default, it also stops when the namespace's firewall stops, and doesn't start if the firewall fails to load: `networking.namespaces.<name>.requireFirewall = false` turns that off.

**To stop a namespace**, stop `netns@app.service`. Everything in the namespace stops with it, including attached services, moved interfaces go back to the host, and the namespace is deleted. To bring it back, start `netns-app.target`, along with the attached services you want running:

```console
$ systemctl stop netns@app.service
$ systemctl start netns-app.target nginx.service
```

**A configuration change** never deletes and recreates the namespace. As on a host, `nixos-rebuild switch` restarts or reloads only the units whose configuration changed. For example, a new firewall rule reloads the namespace's firewall, and attached services keep running.

**A veth pair between two namespaces** is deleted when either namespace stops, and created again when it starts. Everything set on its ends, such as addresses, comes back with it. [Limitations](../reference/limitations.md#when-an-interface-is-removed) explains what that means for bridges and bonds.

## Extras Module: Ergonomics

`nixosModules.netns-extras` adds shorter options for common setups. It includes `nixosModules.default`, so import it in place of that module. Each of its options only writes options that NixOS and `nixosModules.default` already have, so you can always write the same setup without it.

### Veth addresses, routes and masquerading

Each end of a veth gets three options: `addresses`, `routes`, and `masquerade`. The example below gives the namespace from [Your First Namespace](#your-first-namespace) access to the internet through the host:

```nix
networking.veths.vapp = {
  _host = {
    addresses = [ "10.250.0.1/30" ];
    # The host masquerades the namespace's traffic, so it leaves the host
    # with the host's address.
    masquerade = true;
  };
  app = {
    addresses = [ "10.250.0.2/30" ];
    # All IPv4 traffic goes through the host's end, 10.250.0.1.
    routes = [ "0.0.0.0/0" ];
  };
};

networking.namespaces.app.config.networking.nameservers = [ "9.9.9.9" ];
```

`addresses` sets the end's addresses, and takes IPv6 addresses too. `routes` sends traffic for each subnet through the other end, to the other end's first address of the same family. `masquerade` puts the end in `networking.nat.internalInterfaces` wherever the end is, which also turns on forwarding there.

### Port forwards

`networking.namespaces.<name>.portForwards` forwards ports from the host to a service in the namespace. The example below forwards port `8080` on the host's `eth0` to nginx in the namespace:

```nix
# Port forwards take traffic that comes in on this interface.
networking.nat.externalInterface = "eth0";
# Port forwards masquerade connections with an nftables table on the host.
networking.nftables.enable = true;

networking.namespaces.app.portForwards = [
  { port = 80; hostPort = 8080; }
];
```

The forward goes to the first address of the namespace's end of its veth to the host. The port is opened in the namespace's firewall on that veth only, so it isn't open on the namespace's other interfaces, such as a VPN tunnel. By default, the host also masquerades the forwarded connections, so replies come back over the veth whatever the namespace's default route is. The service then sees the host's address in place of each client's. With `masquerade = false`, the service sees each client's address, but the namespace then needs a route back to the clients through the veth.

### Kill switch

`networking.namespaces.<name>.killSwitch` lets new connections leave the namespace only through the listed interfaces, such as a VPN tunnel:

```nix
networking.namespaces.app.killSwitch = {
  # New connections leave only through wg0.
  interfaces = [ "wg0" ];
  # Except connections to the LAN, which may leave through any interface.
  allowedEgress = [ "192.168.1.0/24" ];
};
```

The kill switch doesn't drop replies, so a port forward from the host keeps working. It's an nftables table in the namespace, so the namespace must use nftables, which is the default. Attached services start only after the table is loaded, unless `requireFirewall` is off. `allowedEgress` only allows the connections, so the namespace still needs a route to each subnet in it.

The [VPN Tunnel](vpn-tunnel.md) guide uses all three together.

## Pitfalls
Here are some common pitfalls worth knowing when using netns-nixos:

**Services in `config` don't run**

```nix
networking.namespaces.app.config = {
  # Doesn't run: only networking runs in the namespace, and evaluation warns
  # about other services.
  services.transmission.enable = true;
};

# Instead, enable the service on the host and attach it.
services.transmission.enable = true;
systemd.services.transmission.networkNamespace = "app";
```

**`openFirewall` opens the host's firewall**

```nix
# Opens the port in the host's firewall: the service's module doesn't know
# the service runs in a namespace.
services.transmission.openFirewall = true;

# Instead, open the port in the namespace's firewall.
networking.namespaces.app.config.networking.firewall.allowedTCPPorts = [ 9091 ];
```

**Without nameservers, attached services use the host's**

```nix
networking.namespaces.app.config = {
  # Without this, attached services read the host's /etc/resolv.conf, and
  # send their queries from inside the namespace to the host's nameservers.
  # The namespace may not reach them, such as 127.0.0.53 on a host with
  # systemd-resolved.
  networking.nameservers = [ "9.9.9.9" ];
};
```

**Interfaces must be in the namespace**

```nix
networking.namespaces.app.config = {
  # Doesn't work: eth1 is on the host, so the VLAN has no parent in the
  # namespace. Evaluation warns.
  networking.vlans.vlan10 = { id = 10; interface = "eth1"; };
};

# Instead, also move eth1 into the namespace.
networking.namespaces.app.interfaces = [ "eth1" ];
```

**Override a networking unit in `config`**

```nix
networking.namespaces.app.config = {
  # Changes the namespace's firewall unit, netns-app-nftables.service on the
  # host. The names of networking units and network targets in it, such as
  # network-online.target, mean the namespace's.
  systemd.services.nftables.serviceConfig.TimeoutStartSec = 30;

  # Doesn't run: a namespace has no DHCP by default, so NixOS defines no
  # dhcpcd unit to override, and evaluation warns.
  systemd.services.dhcpcd.serviceConfig.Restart = "always";
};
```

Overriding `netns-app-nftables.service` on the host also works, but unit names there keep their host meaning, so the override would have to name the namespace's units, such as `netns-app-online.target`, by hand.

**Scripts must use the namespace's unit names**

```console
$ systemctl restart network-addresses-eth1.service
# This restarts the host's address unit for eth1, not the namespace's.
# The namespace's unit has the namespace's prefix.
$ systemctl restart netns-app-network-addresses-eth1.service
```

**Tools come from the host**

```nix
# Commands run in the namespace, such as `ip netns exec app nft list ruleset`,
# use the host's programs. Evaluation warns about the ones the host lacks.
environment.systemPackages = [ pkgs.nftables pkgs.wireguard-tools ];
```

[Limitations](../reference/limitations.md) lists everything else that doesn't work in a namespace, and what to do instead.
