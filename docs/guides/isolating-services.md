# Isolating Services

This guide runs three services, `a`, `b` and `c`, each in a namespace of its own, and controls which service may open connections to which. To do that, the guide builds a module. You list the namespaces and which of them may talk to which, and the module builds the networking between them.

The guide shows two ways to build that networking: a router namespace that all the services connect through, or a veth pair between each two services that talk. Both are complete modules with tests, in the repository's [`examples/isolating-services`](../../examples/isolating-services) directory. This guide shows only the parts of them that matter.

## The scenario

In this guide, a service "talks to" another service when it may open connections to it. A service may always answer a connection that another service opened.

| Service | Talks to |
|---|---|
| `a` | `b`, `c`, and the LAN |
| `b` | `c` |
| `c` | no one |

The namespaces refuse every other connection. For example, `b` can't open a connection to `a`, even though `a` can open a connection to `b`.

**Why not systemd's IP address filtering?**

systemd can already limit a service's network access. Its `IPAddressAllow=` and `IPAddressDeny=` directives limit which addresses a service exchanges traffic with. These directives decide by address, though, and every service on the host shares the host's addresses, including `127.0.0.1`. To refuse connections from `b`, `a` would have to deny the address that `b` connects from. `c` connects from the same address, and `a`'s own connections to `b` and `c` use it too, so the rule would cut those connections off as well. In a namespace of its own, each service has its own interfaces and addresses, so a firewall rule can tell the services apart.

## The module's options

Both ways of building the networking take the same options, which [`options.nix`](../../examples/isolating-services/options.nix) declares:

| Option | What it does |
|---|---|
| `isolation.namespaces.<name>.id` | A number unique among the namespaces, which the namespace's addresses are made from |
| `isolation.namespaces.<name>.ports` | The TCP ports the namespace's service listens on |
| `isolation.namespaces.<name>.talksTo` | The namespaces this namespace may open connections to, on their ports |
| `isolation.namespaces.<name>.lan` | Whether this namespace may open connections to the LAN |
| `isolation.lanSubnet` | The LAN's subnet |

With these options, the scenario looks like this, as in [`services.nix`](../../examples/isolating-services/services.nix):

```nix
isolation = {
  lanSubnet = "192.168.1.0/24";
  namespaces = {
    a = { id = 1; ports = [ 80 ]; talksTo = [ "b" "c" ]; lan = true; };
    b = { id = 2; ports = [ 80 ]; talksTo = [ "c" ]; };
    c = { id = 3; ports = [ 80 ]; };
  };
};
```

Each service runs in its namespace as the [Basics](basics.md) guide shows, for example with `systemd.services.<name>.networkNamespace = "a"`. The module also sets `isolation.addresses`, which holds each namespace's address. The services connect to each other at those addresses.

## Option 1: A router namespace

In the first option, each service's namespace has one veth, to a namespace named `router`. The router forwards traffic between the services, and the router's firewall decides which new connections it forwards. The router also reaches the LAN, through a veth to the host. [`router.nix`](../../examples/isolating-services/router.nix) builds this option.

```mermaid
flowchart LR
  a["a<br>10.200.1.2"] --- router
  b["b<br>10.200.2.2"] --- router
  c["c<br>10.200.3.2"] --- router
  router["router<br>(its firewall decides)"] --- host --- LAN
```

Each service's veth to the router has a subnet of its own, `10.200.<id>.0/30`, and each service sends all of its traffic to the router. Each service's own firewall opens the service's ports on that veth. The host masquerades the router's traffic to the LAN, so the LAN needs no route back to the services.

The policy lives in the router's configuration. For the scenario, the module gives the router this configuration:

```nix
networking.namespaces.router = {
  # The router forwards traffic. An `all` sysctl changes every interface that
  # exists when it's applied, and an interface created later takes the
  # `default` value, so both are set, as networking.nat does.
  sysctl."net.ipv4.conf.all.forwarding" = true;
  sysctl."net.ipv4.conf.default.forwarding" = true;

  config.networking.firewall = {
    filterForward = true;
    extraForwardRules = ''
      iifname "ve-a" oifname "ve-b" tcp dport { 80 } accept
      iifname "ve-a" oifname "ve-c" tcp dport { 80 } accept
      iifname "ve-a" oifname "ve-host" ip daddr 192.168.1.0/24 accept
      iifname "ve-b" oifname "ve-c" tcp dport { 80 } accept
    '';
  };
};
```

`filterForward = true` makes NixOS's firewall filter the traffic that the router forwards. The firewall then forwards replies to connections it has already let through, and drops every new connection that no rule in `extraForwardRules` accepts. Each of those rules accepts new connections that come in on one interface (`iifname`) and go out on another (`oifname`). Each `talksTo` entry becomes one rule, from the talking namespace's veth to the other namespace's veth, on the other namespace's ports. `lan = true` becomes a rule from the namespace's veth to the router's veth to the host, for addresses on the LAN. So the four rules are the whole policy.

A service's namespace doesn't wait for the router. If a service starts before the router is up, the service's first connections fail.

## Option 2: Veth pairs

In the second option, each `talksTo` entry gets a veth pair between the two namespaces. In each namespace, the veth to namespace `x` is named `ve-x`. A namespace that may reach the LAN also gets a veth to the host. [`veth-pairs.nix`](../../examples/isolating-services/veth-pairs.nix) builds this option.

In the diagram below, each arrow that starts at a namespace is one veth pair. The arrow points from the namespace that may open connections to the namespace that answers them.

```mermaid
flowchart LR
  a -- "ve-b ─ ve-a" --> b
  a -- "ve-c ─ ve-a" --> c
  b -- "ve-c ─ ve-b" --> c
  a -- "ve-host ─ ve-a" --> host --> LAN
```

Each namespace has one address, `10.200.0.<id>`, on every veth to another namespace, and a route to the address at the other end of each veth. The veth to the host works the same way as the router's veth to the host in option 1.

In this option, each namespace's own firewall holds the policy. A namespace opens its ports only on the veths from the namespaces that talk to it. For example, only `a` talks to `b`, so the module gives `b` this setting:

```nix
networking.namespaces.b.config.networking.firewall.interfaces.ve-a.allowedTCPPorts = [ 80 ];
```

That setting, and the same setting for `ve-a` and `ve-b` in `c`, cover the whole scenario, because of three defaults:

- **Replies get through.** A namespace's firewall lets in replies to the connections that the namespace opened.
- **The other direction is refused.** `a` opens no ports on `ve-b`, so `a`'s firewall refuses any connection that `b` opens over that veth pair.
- **No namespace passes traffic on.** A namespace doesn't forward traffic unless its configuration turns forwarding on, for example with `networking.nat`. So `b` can't pass `a`'s traffic on to `c`, or `c`'s traffic on to `a`.

The example only accepts `talksTo` entries that go one way. If `a` and `b` talked to each other, each direction's veth pair would give `a` an interface named `ve-b`, so the example rejects that configuration with an assertion. A module could instead link both directions with one veth pair, and open each side's ports on it.

## Choosing an option

| | Router namespace | Veth pairs |
|---|---|---|
| Veths | One for each service, plus one to the host | One for each `talksTo` entry, plus one to the host for each namespace with LAN access |
| Where the policy is | In the router, which the services can't change | In each service's own namespace, where a service with `CAP_NET_ADMIN`, the capability to change network settings, could change its firewall and routes |
| When something stops | When the router stops, no service can reach another | When a namespace stops, its veth pairs stop with it |
| Two namespaces that talk to each other | Two rules | One shared veth pair, which the example doesn't build |
| Letting the host or the LAN connect to the services | A rule in the router, and a route on the host | A veth to the host for each namespace that needs it |

The router namespace keeps the policy in one place, out of the services' reach, so it fits most uses better. With veth pairs, no router is needed and nothing forwards traffic between the services, which suits a few services with fixed links.

## What the examples don't cover

- **The host or the LAN connecting to the services.** Neither example lets the host or the LAN open connections to a service. In option 1, the host would need a route to `10.200.0.0/16` through the router, and the router would need a rule for it. A port forward from the host to a service is another way.
- **The internet.** `lan = true` only lets a namespace reach `lanSubnet`. To reach the internet, a namespace needs a rule, or a route, for every address outside the private ranges.
- **DNS.** Neither example sets nameservers. A service can only look names up if its namespace's `config` sets `networking.nameservers`, and the namespace can reach those nameservers.
- **The host's own LAN address.** The host is on the LAN, so a namespace with `lan = true` can also open connections to the host's LAN address, on any port that the host's firewall opens.
