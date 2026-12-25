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

A namespace starts with only a loopback interface. Every other interface in it comes from one of these.

**A veth pair** links two places, each of which is the host or a namespace. `networking.veths.<pair>` declares one, with an attribute for each end, named after where the end is: `_host` for the host, or the namespace's name. Here is an example of a veth pair between two namespaces:

```nix
networking.veths.backend = {
  # ve-backend in namespace app, and ve-backend in namespace db
  app.config.ipv4.addresses = [ { address = "10.251.0.1"; prefixLength = 30; } ];
  db.config.ipv4.addresses = [ { address = "10.251.0.2"; prefixLength = 30; } ];
};
```

**A host interface**, such as a physical NIC, can move into the namespace. It moves in when the namespace starts, and back to the host when the namespace stops. The kernel keeps an interface's MAC address and MTU when it moves, so those are set on the host. Everything else is set in `config`:

```nix
networking.namespaces.app = {
  interfaces = [ "eth1" ];
  config.networking.interfaces.eth1.ipv4.addresses = [ { address = "192.168.5.2"; prefixLength = 24; } ];
};
# Set on the host, and kept when eth1 moves.
networking.interfaces.eth1.mtu = 9000;
```

**An interface created in `config`**, such as a VLAN, bond, bridge, macvlan, tunnel, WireGuard interface or tun/tap device (`virtual = true`), is created inside the namespace. Any interface it's built on must also be in the namespace: a VLAN's parent and a bridge's members have to be veth ends or moved interfaces in the same namespace.

```nix
networking.namespaces.app = {
  interfaces = [ "eth1" ];
  # VLAN 10 on eth1, which is in the namespace.
  config.networking.vlans.vlan10 = { id = 10; interface = "eth1"; };
};
```

**A WireGuard interface with its socket on the host** is declared on the host, with `interfaceNamespace` naming the namespace. The interface is in the namespace, so the namespace's traffic goes into the tunnel, and the tunnel's encrypted traffic leaves from the host ([wireguard.com/netns](https://www.wireguard.com/netns/)). This is how a namespace sends all of its traffic through a VPN, as the [VPN Namespace](vpn-namespace.md) guide shows:

```nix
networking.wireguard.interfaces.wg0 = {
  interfaceNamespace = "app";
  ips = [ "10.64.1.2/32" ];
  privateKeyFile = "/secrets/wg0.key";
  peers = [ { publicKey = "…"; endpoint = "1.2.3.4:51820"; allowedIPs = [ "0.0.0.0/0" ]; } ];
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

**A veth pair between two namespaces** is deleted when either namespace stops, and created again when it starts. Everything set on its ends, such as addresses, comes back with it. [Limitations](../limitations.md#when-an-interface-goes-away) explains what that means for bridges and bonds.
