# VPN Tunnel

This guide runs Transmission, a BitTorrent client, in a namespace named `wg` whose traffic to the internet goes only through a WireGuard tunnel to a VPN provider. Clients on the LAN, `192.168.1.0/24`, reach Transmission's web interface through port `9091` on the host. Transmission can still reach a NAS on the LAN, `192.168.1.10`, outside the tunnel. Each step below adds one part, and [The whole configuration](#the-whole-configuration) collects them.

The guide uses the options of `nixosModules.netns-extras`, which the [Basics](basics.md#extras-module-ergonomics) guide introduces. If you're switching from VPN-Confinement, [Coming from VPN-Confinement](#coming-from-vpn-confinement) maps its options to the steps here.

## 1. The tunnel

The WireGuard interface is declared on the host, and `interfaceNamespace` puts it in the namespace:

```nix
networking.wireguard.interfaces.wg0 = {
  interfaceNamespace = "wg";
  # The address, key and peer your VPN provider gives you.
  ips = [ "10.64.1.2/32" ];
  privateKeyFile = "/secrets/wg0.key";
  peers = [ { publicKey = "…"; endpoint = "1.2.3.4:51820"; allowedIPs = [ "0.0.0.0/0" "::/0" ]; } ];
};

networking.namespaces.wg.config = {
  # The VPN provider's nameserver, reached through the tunnel.
  networking.nameservers = [ "10.64.0.1" ];
};
```

WireGuard creates `wg0` on the host and then moves it into the namespace. Its socket stays on the host, so the tunnel's encrypted traffic leaves through the host's own internet connection, while traffic inside the namespace goes into `wg0` ([wireguard.com/netns](https://www.wireguard.com/netns/)). Because `allowedIPs` covers every address, `wg0` gets the namespace's default route. The [NixOS wiki](https://wiki.nixos.org/wiki/WireGuard) explains the other WireGuard options.

## 2. Attaching Transmission

Transmission is configured on the host as usual, and attached to the namespace:

```nix
services.transmission.enable = true;
systemd.services.transmission.networkNamespace = "wg";
```

Transmission now reaches the internet only through the tunnel, because `wg0` is the only interface in the namespace besides loopback. If the VPN server can't be reached, Transmission's traffic still goes into `wg0`, and goes no further.

## 3. Reaching the web interface from the LAN

A veth pair links the namespace to the host, and a port forward sends port `9091` on the host's LAN interface to Transmission:

```nix
networking.veths.wg = {
  _host.addresses = [ "192.168.15.5/24" ];
  wg.addresses = [ "192.168.15.1/24" ];
};

# Port forwards take traffic that comes in on the host's LAN interface.
networking.nat.externalInterface = "eth0";
# Port forwards masquerade connections with an nftables table on the host.
networking.nftables.enable = true;

networking.namespaces.wg.portForwards = [ { port = 9091; } ];
```

The host itself reaches the web interface at `http://192.168.15.1:9091`.

By default, the host masquerades forwarded connections, so Transmission sees every client as `192.168.15.5`, and replies go back over the veth. To let Transmission see each client's own address, for example to list allowed clients in its `rpc-whitelist`, turn masquerading off and route replies to the LAN over the veth:

```nix
networking.veths.wg.wg.routes = [ "192.168.1.0/24" ];
networking.namespaces.wg.portForwards = [ { port = 9091; masquerade = false; } ];
```

Without the route, replies to LAN clients would follow the default route into the tunnel.

## 4. Opening ports on the tunnel

Other BitTorrent peers reach Transmission through the tunnel. Open Transmission's peer port in the namespace's firewall, on `wg0` only:

```nix
networking.namespaces.wg.config.networking.firewall.interfaces.wg0 = {
  allowedTCPPorts = [ 60729 ];
  allowedUDPPorts = [ 60729 ];
};
```

The VPN provider must also forward this port to you, and Transmission's `peer-port` setting must match it.

## 5. Kill switch

Since step 3, the namespace has a second interface, the veth to the host. The routes still send internet traffic into the tunnel, and if WireGuard stops, `wg0` and its default route go away, leaving no route to the internet. A mistake can still send traffic out unencrypted, though, such as a default route through the veth or a new interface in the namespace. The kill switch guards against that:

```nix
networking.namespaces.wg.killSwitch.interfaces = [ "wg0" ];
```

New connections can then leave the namespace only through `wg0`. Replies leave through any interface, so the port forward keeps working. Transmission starts only after the namespace's firewall has loaded the kill switch.

## 6. Reaching a LAN host outside the tunnel

Reaching the NAS at `192.168.1.10` takes three settings:

```nix
networking.veths.wg = {
  # The NAS sees the host's address, so it can reply without a route to the veth.
  _host.masquerade = true;
  # The connection goes over the veth instead of into the tunnel.
  wg.routes = [ "192.168.1.0/24" ];
};

# The kill switch lets the connection out.
networking.namespaces.wg.killSwitch.allowedEgress = [ "192.168.1.10/32" ];
```

The route to the LAN is the same one that keeps client addresses in [step 3](#3-reaching-the-web-interface-from-the-lan).

## The whole configuration

The configuration below combines every step, and keeps each client's address for Transmission. Each comment names the step that explains the part below it.

```nix
# (1) the tunnel
networking.wireguard.interfaces.wg0 = {
  interfaceNamespace = "wg";
  ips = [ "10.64.1.2/32" ];
  privateKeyFile = "/secrets/wg0.key";
  peers = [ { publicKey = "…"; endpoint = "1.2.3.4:51820"; allowedIPs = [ "0.0.0.0/0" "::/0" ]; } ];
};

networking.veths.wg = {
  _host = {
    # (3) the host's end of the veth
    addresses = [ "192.168.15.5/24" ];
    # (6) the NAS sees the host's address
    masquerade = true;
  };
  wg = {
    # (3) the namespace's end of the veth
    addresses = [ "192.168.15.1/24" ];
    # (3) replies to LAN clients, and (6) connections to the NAS
    routes = [ "192.168.1.0/24" ];
  };
};

# (3) the host's LAN interface, which port forwards take traffic from
networking.nat.externalInterface = "eth0";

networking.namespaces.wg = {
  config = {
    # (1) the VPN provider's nameserver
    networking.nameservers = [ "10.64.0.1" ];
    # (4) the peer port, open on the tunnel
    networking.firewall.interfaces.wg0 = {
      allowedTCPPorts = [ 60729 ];
      allowedUDPPorts = [ 60729 ];
    };
  };
  # (3) host port 9091 to the web interface, keeping client addresses
  portForwards = [ { port = 9091; masquerade = false; } ];
  killSwitch = {
    # (5) new connections leave only through the tunnel
    interfaces = [ "wg0" ];
    # (6) except to the NAS
    allowedEgress = [ "192.168.1.10/32" ];
  };
};

# (2) Transmission, in the namespace
services.transmission.enable = true;
systemd.services.transmission.networkNamespace = "wg";
```

## Coming from VPN-Confinement

[VPN-Confinement](https://github.com/Maroka-chan/VPN-Confinement) is a NixOS module that runs services in a namespace whose traffic goes through a WireGuard tunnel. This guide builds the same setup as VPN-Confinement's own example. It also uses VPN-Confinement's default addresses, `192.168.15.1` in the namespace and `192.168.15.5` on the host, so settings that name them, such as Transmission's `rpc-bind-address`, keep working.

| VPN-Confinement | netns-nixos | Step |
|---|---|---|
| `vpnNamespaces.<name>.enable` | `networking.namespaces.<name>`, on by default | |
| `wireguardConfigFile` | `networking.wireguard.interfaces.<interface>` with `interfaceNamespace`. The file's `DNS` line goes to `networking.nameservers` in `config`. | [1](#1-the-tunnel) |
| `systemd.services.<name>.vpnConfinement` | `systemd.services.<name>.networkNamespace` | [2](#2-attaching-transmission) |
| `namespaceAddress`, `bridgeAddress` and their IPv6 versions | `addresses` on the ends of `networking.veths.<pair>` | [3](#3-reaching-the-web-interface-from-the-lan) |
| `portMappings` | `portForwards`, with `hostPort` for `from`, `port` for `to`, and one forward for each protocol | [3](#3-reaching-the-web-interface-from-the-lan) |
| `allowedIngress` | `routes` on the namespace's end of the veth, needed with `masquerade = false` | [3](#3-reaching-the-web-interface-from-the-lan) |
| `vpn.allowedTCPPorts`, `vpn.allowedUDPPorts` | `networking.firewall.interfaces.wg0` in `config` | [4](#4-opening-ports-on-the-tunnel) |
| The built-in kill switch | `killSwitch.interfaces` | [5](#5-kill-switch) |
| `allowedEgress` | `killSwitch.allowedEgress`, `routes` on the namespace's end, and `masquerade` on the host's end | [6](#6-reaching-a-lan-host-outside-the-tunnel) |
| `dnssd` | Avahi on the host, as below | |

A few things work differently:

- **Changing settings.** VPN-Confinement reads its WireGuard configuration file, and applies changes to it when its units are reloaded or restarted. With netns-nixos, the settings are part of your NixOS configuration, and `nixos-rebuild switch` applies them.
- **Port forwards** take only the traffic that comes in on `networking.nat.externalInterface`, here `eth0`. To forward a port from another interface, add a forward with `hostInterface` set to it.
- **mDNS announcements**, which VPN-Confinement's `dnssd` makes, aren't part of netns-nixos. To announce the web interface on the LAN, run Avahi on the host, with `services.avahi.publish.enable`, and describe the service in `services.avahi.extraServiceFiles` with the host's port, `9091`. LAN clients then find the host's address, and reach Transmission through the port forward.
