# Compared with other approaches

This page compares netns-nixos with the usual alternatives on NixOS: units written by hand, [ifstate](https://wiki.nixos.org/wiki/IfState) and [VPN-Confinement](https://github.com/Maroka-chan/VPN-Confinement). For each, it covers what netns-nixos adds, what it lacks, and how to get the same result with it.

| | netns-nixos | Units by hand | ifstate | VPN-Confinement |
|---|---|---|---|---|
| Configured with | NixOS's `networking.*` | shell scripts | ifstate's own settings | VPN-specific options |
| Interfaces | veths, moved NICs, anything `networking.*` creates | anything, by hand | broad, across namespaces | WireGuard, and a bridge to the host |
| Firewall | `networking.firewall`, `networking.nat` | by hand | none | built-in rules |
| DNS for services | the namespace's nameservers, prevents leaks | by hand | none | hides the host's nscd |
| Running services in it | services, sockets, containers, takes care of edge cases | by hand | by hand | services |
| The host's networking | unchanged | unchanged | replaced by ifstate | unchanged |

## Units by hand

The common recipe is a `netns@` template unit that runs `ip netns add`, a script that sets up interfaces with `ip`, and services with `NetworkNamespacePath=` and bind mounts for DNS. netns-nixos replaces each piece with an option, and handles what you'd otherwise write yourself: making sure [namespaces are isolated](how-it-works.md#per-namespace-state), the [services ordering](how-it-works.md#services-ordering), and [warning](how-it-works.md#detecting-configuration-that-cant-work) at build time about configuration that can't work. It also handles edge cases that units by hand tend to get wrong, such as [binding services to the firewall](reference/options.md#networkingnamespacesnamerequirefirewall) so they fail closed, [ordering socket units](reference/options.md#systemdsocketsnamenetworknamespace) without a cycle, and [running a NixOS container](reference/options.md#containersnamenetworknamespacename) in a namespace that can be deleted and created again.

Writing units by hand still has its place. It costs no evaluation, where netns-nixos evaluates a NixOS configuration per namespace. It can run any daemon inside the namespace, where netns-nixos runs only NixOS's networking services there and attaches the rest from the host. It can also adopt a namespace created elsewhere, and join podman or QEMU to it, which netns-nixos has no options for yet (see [Limitations](limitations.md)).

## ifstate

ifstate (`networking.ifstate`, NixOS 25.11) configures all of a host's networking, namespaces included, from one declarative state. It has no firewall and doesn't attach services, both of which netns-nixos does. It also replaces the host's networking and can't be combined with NetworkManager or `networking.useDHCP`, while netns-nixos leaves the host's networking alone.

ifstate is ahead in two places. It can configure interfaces in the initrd, and it links interfaces across namespaces, such as a tunnel whose underlying interface stays on the host. In netns-nixos, an interface's parent or underlying interface must be in the same namespace, except for WireGuard with `interfaceNamespace`.

A typical ifstate namespace, a VLAN on a NIC moved into the namespace with a static route and forwarding, looks like this with netns-nixos:

```nix
networking.namespaces.lab = {
  interfaces = [ "enp2s0" ];
  config = {
    networking.vlans.vlan10 = { id = 10; interface = "enp2s0"; };
    networking.interfaces.vlan10.ipv4 = {
      addresses = [ { address = "10.10.0.1"; prefixLength = 24; } ];
      routes = [ { address = "10.20.0.0"; prefixLength = 16; via = "10.10.0.254"; } ];
    };
    boot.kernel.sysctl."net.ipv4.ip_forward" = 1;
  };
};
```

## VPN-Confinement

VPN-Confinement runs services in a namespace whose traffic goes through a WireGuard tunnel, configured with `vpnNamespaces.<name>` and `systemd.services.<name>.vpnConfinement`. netns-nixos isn't limited to WireGuard; it allows attaching sockets and containers too. For DNS, it runs a name service cache inside the namespace instead of hiding the host's, so lookups keep the host's NSS modules.

VPN-Confinement is quicker to set up. It takes a provider's wg-quick file as is, where netns-nixos needs the settings as `networking.wireguard` options (`wg-quick` support is planned). It also sets up the bridge, port mappings and LAN access with a few options, where netns-nixos needs a veth, addresses and a route. A service behind a WireGuard tunnel, reachable from the LAN, looks like this, with VPN-Confinement's options named in the comments:

```nix
# The tunnel: its interface is in the namespace, its UDP socket stays on the host.
# Its route for 0.0.0.0/0 is the namespace's default route, so when the tunnel is
# down, traffic has no way out but to the LAN.
networking.wireguard.interfaces.wg0 = {
  interfaceNamespace = "vpn";
  ips = [ "10.2.0.2/32" ];
  privateKeyFile = "/run/secrets/wg-key";
  peers = [ {
    publicKey = "…";
    endpoint = "203.0.113.1:51820";
    allowedIPs = [ "0.0.0.0/0" ];
  } ];
};

# accessibleFrom: a veth to the host, and replies to the LAN back through it
networking.veths.vpn = {
  ve-vpn.namespace = "vpn";
  ve-vpn-host.interface.ipv4.addresses = [ { address = "10.250.0.1"; prefixLength = 30; } ];
};

networking.namespaces.vpn = {
  config.networking = {
    interfaces.ve-vpn.ipv4 = {
      addresses = [ { address = "10.250.0.2"; prefixLength = 30; } ];
      routes = [ { address = "192.168.1.0"; prefixLength = 24; via = "10.250.0.1"; } ];
    };
    firewall.interfaces.wg0.allowedTCPPorts = [ 51413 ];    # openVPNPorts
    nameservers = [ "10.2.0.1" ];                           # the VPN's DNS
  };
  # portMappings, with nixosModules.netns-extras: the host's port 9091 to the
  # namespace, opened on the veth only
  portForwards = [ { port = 9091; masquerade = false; } ];
};
networking.nat.externalInterface = "eth0";

systemd.services.transmission.networkNamespace = "vpn";
```
