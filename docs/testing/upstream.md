# Upstream tests

NixOS ("upstream") tests its own networking options with VM tests: virtual machines on test networks, driven by a script that checks addresses, pings, firewall rules and so on. This page explains how this repository runs those tests with each machine's networking inside a namespace, and what keeps a pass honest.

## Why

A namespace's `config` takes NixOS's own networking options. The best evidence that an option behaves the same in a namespace is the test NixOS already has for it, with its assertions as written. Reusing NixOS's tests also holds the module to NixOS's own standard rather than one this repository chose, and it keeps this repository's own tests to what the module adds.

## What changes for a test

A test's machines are called nodes. The harness runs each node as a user of this module would set it up:

| Change | Why |
|---|---|
| The node's networking configuration (`networking.*`) becomes the configuration of a namespace, `sut`. | That's what's being tested: the same networking, inside a namespace. |
| Everything else in the node stays on the host: users, services, packages, kernel modules. | That's where a user writes them. If the whole node went into the namespace's configuration as well, the host would get whatever the namespace's networking happens to need (a service's user, a kernel module, a tool), and a test could pass for a reason a user doesn't get. Instead, a missing piece fails the test or shows as a warning, as it would for a user. |
| The host has no networking of its own: no DHCP and no firewall. | NixOS turns both on by default. They would quietly provide some of what the namespace's networking needs from the host, such as dhcpcd's user and the firewall's tools. |
| The node's test network interfaces move into the namespace. | They're the interfaces the test's networking is written for. The VM's own uplink, `eth0`, isn't part of the test network and stays on the host. |
| The commands the test script runs are attached to the namespace, and so are the node's other services (a web server, a DHCP server, …). | Every `succeed("ping …")` then runs inside the namespace, where the networking is, and the node's servers are reached there, as attached services are for a user. |
| The namespace's services also answer to their usual names (`dhcpcd.service` is an alias of `netns-sut-dhcpcd.service`). A few lines added before the script make its commands use the namespace's targets (`network.target` becomes `netns-sut-network.target`), which can't be aliases because the host keeps its own. | So the script's own lines work as written: `wait_for_unit("dhcpcd.service")` waits for the namespace's dhcpcd. |
| A check added after the script: systemd didn't have to break an ordering cycle. | A cycle means some unit started out of order, which the script itself may not notice. |

A node's specialisations, alternative configurations a test switches to, are split the same way, so switching to one switches the namespace's networking too.

Some tests have configuration the harness can't split, such as configuration shared by every node, or test containers next to the nodes. Those cases are expected not to work, with that reason, rather than pass with networking leaking onto the host.

## Example: `networking.scripted.ipip`

This test has two nodes, `client1` and `client2`, joined by an IP-in-IP tunnel over a shared network. Here's upstream's `client1`; `client2` mirrors it:

```nix
{
  virtualisation.interfaces.enp1s0.vlan = 1;
  networking = {
    useNetworkd = false;  # this variant tests the default, scripted networking
    useDHCP = false;
    ipips.ipip = {
      local = "192.168.1.1";
      remote = "192.168.1.2";
      dev = "enp1s0";
      encapsulation.type = "ipip";
    };
    nftables.enable = true;
    firewall.extraInputRules = "meta l4proto 4 accept";
    interfaces.enp1s0.ipv4.addresses = lib.mkOverride 0 [ { address = "192.168.1.1"; prefixLength = 24; } ];
    interfaces.ipip.ipv4.addresses = lib.mkOverride 0 [ { address = "192.168.10.1"; prefixLength = 24; } ];
  };
}
```

The harness runs it as if the node had been written like this:

```nix
{
  virtualisation.interfaces.enp1s0.vlan = 1;  # the VM's network card: hardware, so on the host

  networking.useDHCP = false;                 # no networking of the host's own
  networking.firewall.enable = false;

  networking.namespaces.sut = {
    interfaces = [ "enp1s0" ];                # the test interface, moved into the namespace
    config.networking = {                     # upstream's networking, unchanged
      useNetworkd = false;
      useDHCP = false;
      ipips.ipip = { local = "192.168.1.1"; remote = "192.168.1.2"; dev = "enp1s0"; encapsulation.type = "ipip"; };
      nftables.enable = true;
      firewall.extraInputRules = "meta l4proto 4 accept";
      interfaces.enp1s0.ipv4.addresses = lib.mkOverride 0 [ { address = "192.168.1.1"; prefixLength = 24; } ];
      interfaces.ipip.ipv4.addresses = lib.mkOverride 0 [ { address = "192.168.10.1"; prefixLength = 24; } ];
    };
  };

  systemd.services.backdoor.networkNamespace = "sut";  # the test script's commands
}
```

In the namespace, the firewall (`nftables`), the tunnel (`ipip-netdev`) and the addresses of `enp1s0` and `ipip` run as `netns-sut-*` units. The node has no other services to attach, and the test needs no adjustments (see below).

Upstream's script then runs with every line as written, between the harness's two additions (the target names before it, the ordering-cycle check after it):

```python
start_all()

with subtest("Wait for networking to be configured"):
    client1.wait_for_unit("network.target")  # the namespace's network target
    client2.wait_for_unit("network.target")

    # Print diagnostic information
    client1.succeed("ip addr >&2")           # the namespace's interfaces
    client2.succeed("ip addr >&2")

with subtest("Test IPIP tunnel"):
    client1.wait_until_succeeds("ping -c 1 192.168.10.1")
    client1.wait_until_succeeds("ping -c 1 192.168.10.2")

    client2.wait_until_succeeds("ping -c 1 192.168.10.1")
    client2.wait_until_succeeds("ping -c 1 192.168.10.2")
```

The pings run inside each node's namespace and reach the other end through the tunnel. That works only if the tunnel was created in the namespace, on an interface moved into it, and the namespace's firewall lets the tunnel's packets in. When this case passes, it shows exactly that.

## Adjustments

Sometimes a test needs something on the host that a user of this module would have to add too, and the harness adds it with an **adjustment**. For example, the namespace's dhcpcd runs as the `dhcpcd` user, but users exist host-wide. So the cases that run dhcpcd declare the user on the host, as a user of this module has to. An adjustment never changes what the test checks.

Adjustments are either:

- **User-facing**: something a user writing the same configuration has to add too. These are the ones to copy into your own configuration. Each, with what it tells users to do, is in the first section of [`tests/upstream/adjustments.nix`](../../tests/upstream/adjustments.nix).
- **Internal**: needed only because of how the harness runs the test. For example, the test script drives each machine from a shell the harness attaches to the namespace, and a test that stops the namespace's firewall would stop that shell too. Users don't need these. They're in the file's last section.

## What keeps a pass honest

Every case's expectation and adjustments are in one file, [`tests/upstream/cases.nix`](../../tests/upstream/cases.nix). It lists each upstream test, the way NixOS's own list of tests does. For each case it says:

- whether it's expected to work;
- if not, why: the module warns about its configuration (unsupported), or a known issue, with what the test checks;
- for a works-anyway case, which warnings don't affect what it checks, and why;
- the adjustments it runs with;
- or that it's untriaged.

[Testing](index.md#expectations) explains each expectation and why it exists. The rules:

- **Test scripts keep every line as written.** The harness only adds lines before the script (the namespace's target names) and after it (the ordering-cycle check). No assertion is edited, removed, weakened or skipped, and no timeout is raised.
- **Nodes change only as described above.** That covers the same changes for every test, plus the case's adjustments listed in `cases.nix`. An adjustment never changes an option the test checks, and never works around something [Limitations](../limitations.md) lists as unsupported.
- **Expectations are checked.** Evaluation fails if a case marked works gets a warning, if a case marked unsupported no longer does, or if a works-anyway case's warnings change. A NixOS update that adds a test fails too, until the test is listed in `cases.nix`, at least as untriaged.
- **Cases expected not to work are run too.** Their tests must fail. One that starts passing fails the run, so its expectation gets revisited.

When a case's test fails, the fix is looked for in this order:

1. Fix the harness, if it set the test up differently from how a user would. The fix applies to every case.
2. Fix the module, if it's something the module should handle.
3. Add an adjustment: a user-facing one if it's something users have to configure themselves, or an internal one if only this test's setup needs it.
4. Add a warning to the module, if it can't work and the configuration shows it. The case is then unsupported.
5. Mark it a known issue, with the reason, if only the test script shows the problem.

Fixes earlier in the list are preferred because they help users too. Only the last two leave the case not working.
