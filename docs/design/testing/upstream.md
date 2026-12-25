# Upstream tests

NixOS ("upstream") tests its own networking options with VM tests. In each test, a script starts virtual machines on test networks and checks their addresses, pings, firewall rules and so on. This page explains how this repository runs those tests with each machine's networking inside a namespace, and the rules that keep a pass honest.

## Why

A namespace's `config` takes NixOS's own networking options. So the best evidence that an option behaves the same in a namespace is the test NixOS already has for it, with its checks as written. Reusing NixOS's tests also holds the module to NixOS's standard, rather than to one this repository chose.

## Test Harness

The harness sets up each of a test's machines, called nodes, in a separate non-root namespace (`sut`). The node's networking configuration (`networking.*`) becomes the configuration of the namespace and the node's test network interfaces move into the namespace. The host gets no networking of its own, so that nothing on the host quietly provides what the namespace's networking needs.

We inject a few lines before each test script to rewrite referenced networking services. Otherwise the test script is run, unchanged. We also add a check that systemd didn't have to break an ordering cycle.

## Example: `networking.scripted.ipip`

This test has two nodes, `client1` and `client2`, joined by an IP-in-IP tunnel over a shared network. Here's upstream's `client1`, and `client2` mirrors it:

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

In the namespace, the firewall (`nftables`), the tunnel (`ipip-netdev`) and the addresses of `enp1s0` and `ipip` run as `netns-sut-*` units. The node has no other services to attach, and the test needs no [adjustments](#adjustments).

Upstream's script then runs with every line as written, between the harness's two additions (the rewriting of target names and the ordering-cycle check):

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

Sometimes a test needs something more on the host than the split above gives it. The harness adds it with an **adjustment**, which never changes what the test checks. There are two kinds of adjustment:

- **User-facing**: something a user writing the same configuration has to add too. For example, the namespace's dhcpcd runs as the `dhcpcd` user, and users exist host-wide, so the cases that run dhcpcd declare that user on the host. These are the adjustments to copy into your own configuration. The first section of [`tests/suites/upstream/adjustments.nix`](../../../tests/suites/upstream/adjustments.nix) lists each one, with what it tells users to do.
- **Internal**: something needed only because of how the harness runs the test. For example, the test script drives each machine from a shell that the harness attaches to the namespace, so a test that stops the namespace's firewall would stop that shell too. Users don't need these adjustments. They're in the file's last section.

When a case's test fails, a fix is looked for in this order:

1. Fix the harness, if it set the test up differently from how a user would. The fix applies to every case.
2. Fix the module, if the module should handle the problem.
3. Add an adjustment: a user-facing one if users have to configure the same thing themselves, or an internal one if only this test's setup needs it.
4. Add a warning or an assertion to the module, if the configuration can't work and shows it. An assertion is for configuration that picks a networking daemon that doesn't run in a namespace, and the case is then rejected. Otherwise, a warning makes the case unsupported.
5. Mark the case a known issue, with the reason, if only the test script shows the problem.

Earlier fixes are preferred. Only the last two leave the case not working.
