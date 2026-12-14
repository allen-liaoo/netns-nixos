# How it works

This page describes what the module sets up when you declare a namespace. It covers which units run, the order they start in, and what changes for a service attached to the namespace. [Limitations](limitations.md) lists what doesn't work in a namespace.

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

## A namespace's configuration

`networking.namespaces.<name>.config` is evaluated as a NixOS configuration of its own, the way `containers.<name>.config` is, so its `networking.*` options mean what they mean on the host. Only its networking is used: interfaces, addresses and routes, the firewall, NAT, `net.*` sysctls and nameservers.

A few defaults differ from the host's:

- `networking.nftables.enable = true`: the firewall uses nftables.
- `networking.useDHCP = false`: no DHCP unless you ask for it.
- IPv4 forwarding starts off, even if the host forwards. `networking.nat` turns it on, as it does on the host.

## What runs

Each networking service NixOS would run for this configuration runs on the host as a `netns-<name>-<service>` unit, inside the namespace. For example, the firewall is `netns-vpn-nftables.service`, and the addresses of `ve-vpn` are set by `netns-vpn-network-addresses-ve-vpn.service`. These units run NixOS's own scripts, unchanged. The kernel applies whatever they do to the namespace they run in.

The module adds a few units of its own:

| Unit | What it does |
|---|---|
| `netns@vpn.service` | Creates the namespace (`/run/netns/vpn`). Stopping it deletes the namespace and stops everything in it. A configuration change never restarts it. |
| `netns-vpn-sysctl.service` | Applies the namespace's `net.*` sysctls. |
| `netns-vpn-veth-ve-vpn.service` | Creates the veth pair: `ve-vpn` in the namespace, `ve-vpn-host` on the host. |
| `netns-vpn-move-eth1.service` | Moves `eth1` from the host into the namespace, and back when it stops. |
| `netns-vpn-sysctl-links.service` | Applies per-interface sysctls (`net.ipv4.conf.<if>.*`) once the interfaces exist. |
| `netns-vpn-nsncd.service` | A name service cache for the namespace's lookups (see [DNS](#dns)). Only if the host uses nsncd, which NixOS does by default. |

The namespace also has its own copies of the host's network targets:

| Namespace target | Stands for | Reached when |
|---|---|---|
| `netns-vpn-pre.target` | `network-pre.target` | the firewall is loaded and the interfaces exist |
| `netns-vpn-network.target` | `network.target` | addresses and routes are set |
| `netns-vpn-online.target` | `network-online.target` | the namespace is online. Attached services start after this |
| `netns-vpn.target` | `multi-user.target` | everything in the namespace is up |

`netns-vpn.target` is wanted by the host's `multi-user.target`, so the namespace comes up at boot.

## Start order

An arrow means "starts before". Every unit in the namespace stops when `netns@vpn` stops.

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
```

Interfaces are created or moved in only after the firewall is loaded, so the namespace never has an interface without its rules. `ve-vpn-host`, the host's end of the veth, exists before the host's own `network-pre.target`, so the host configures it like any other interface.

## Attached services

A service attached with `systemd.services.<name>.networkNamespace`:

- runs inside the namespace, and so does everything it starts;
- starts after `netns-vpn-online.target`. Starting it on its own brings the whole namespace up;
- stops when the namespace stops;
- uses the namespace's DNS (see [DNS](#dns));
- sees the namespace's copy of the state its networking services keep. For example, `dhcpcd -U` reaches the namespace's dhcpcd.

**`requireFirewall`** is on by default. With it, an attached service doesn't start until the namespace's firewall is active. If the firewall fails to start, the service doesn't start either, and if the firewall stops, the service stops with it. Reloading the firewall (`nixos-rebuild switch`) doesn't restart the service.

It isn't a VPN kill switch, because it follows the firewall's unit, not its rules or a tunnel:

- If a reload of the iptables firewall fails, the rules are gone but the unit stays active. nftables keeps the old rules when a reload fails.
- Rules changed by hand (`ip netns exec vpn nft flush ruleset`) go unnoticed.
- A tunnel going down doesn't stop anything. To keep traffic off other routes, add a firewall rule in `config`.

**Socket units** attached with `systemd.sockets.<name>.networkNamespace` open their listening sockets inside the namespace, and they're bound to it and its firewall like a service. They start early in boot, before the namespace has addresses. A socket that listens on a port alone works, but one with a specific address needs `socketConfig.FreeBind = true`. The service the socket starts must be attached to the same namespace. Otherwise it would accept connections in the namespace but make its own from the host, so evaluation fails.

**NixOS containers** attached with `containers.<name>.networkNamespaceName` are attached like a service, and the container runs inside the namespace. Without `privateNetwork`, which can't be combined with this option, the container shares the namespace's network, including its firewall table. Its own firewall would overwrite the namespace's rules. So turn it off (`networking.firewall.enable = false` in the container), and put its rules in the namespace's `config`.

## DNS

If `config` sets `networking.nameservers`, attached services use those nameservers and search domains: they see the namespace's own `/etc/resolv.conf` in place of the host's.

Programs usually look names up through a cache daemon rather than reading `resolv.conf` themselves. NixOS's default cache, nsncd, runs on the host and would resolve with the host's DNS. So the namespace gets its own nsncd, running inside it, and attached services use that one. With glibc's nscd instead (`services.nscd.enableNsncd = false`), lookups still go through the host's cache and DNS.

systemd-resolved can't be reached from a namespace, so a host that uses it needs `nameservers` set in the namespace.
