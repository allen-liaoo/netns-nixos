# Testing

This page explains how this module is tested, what each kind of test shows, what a case is expected to do, and how its test can end. Together they show how far you can trust the module with a given configuration. [Upstream tests](upstream.md) explains how NixOS's own tests run in a namespace, and [Coverage](coverage.md) explains which options the tests cover.

## Kinds of test

There are three kinds of test, and each shows something the others can't.

### Evaluation checks

An evaluation check builds a host's configuration, but doesn't boot it, and checks the result. These checks show that:

- the right services end up in the namespace;
- configuration that can't work is rejected or warned about, each with its own message;
- many namespaces can coexist on one host.

They're fast, so they cover many configurations, but they can't show that anything works at run time.

| Check | Shows |
|---|---|
| [`tests/netns/eval`](../../tests/netns/eval/default.nix) | A host evaluates with no failed assertions, the right services move into the namespace, and the expected warnings appear. |
| [`tests/extras/eval`](../../tests/extras/eval/default.nix) | Each port forward that can't work fails evaluation with its own message, and configures nothing. |

### This repository's VM tests

These tests boot virtual machines and check what this module adds to NixOS: the namespace's lifecycle, attached services, DNS, sockets, containers, WireGuard with its socket on the host, and port forwards. NixOS's own tests can't cover any of that, because none of it exists in NixOS.

| Test | Shows |
|---|---|
| [`lifecycle`](../../tests/netns/vm/lifecycle.nix) | A namespace boots, reloads its firewall on `switch` without restarting, stops cleanly (returning its NIC to the host) and starts again. |
| [`firewall`](../../tests/netns/vm/firewall.nix) | A namespace's firewall, NAT, user nftables table, `net.*` sysctls and `localCommands` work, and none of it reaches the host. |
| [`dns`](../../tests/netns/vm/dns.nix) | An attached service resolves with the namespace's nameservers and search domains, through nsncd and with its own resolver, and no query leaks to the host's resolver (systemd-resolved). |
| [`wireguard`](../../tests/netns/vm/wireguard.nix) | A tunnel between WireGuard declared in a namespace's `config` and WireGuard on the host with `interfaceNamespace` carries traffic. Each end has its interface and UDP socket in the right namespace, and the host's end comes back when its namespace restarts. |
| [`containers`](../../tests/netns/vm/containers.nix) | A NixOS container with `networkNamespaceName` runs in the namespace with its interfaces and DNS, stops with it, and comes back in the new one. |
| [`sockets`](../../tests/netns/vm/sockets.nix) | A socket unit listens in the namespace and not on the host, the service it starts runs there, and it stops with the namespace's firewall and with the namespace. |
| [`tuntap`](../../tests/netns/vm/tuntap.nix) | tun and tap interfaces are created in the namespace with their type, owner and address, and a host interface with the same name doesn't start the namespace again. |
| [`switch`](../../tests/netns/vm/switch.nix) | Switching a namespace's firewall backend doesn't recreate the veth pairs with an end in it. A change to a pair itself recreates it, and the addresses on its other end come back. |
| [`port-forwards`](../../tests/extras/vm/port-forwards.nix) (extras) | A client on the LAN reaches services in namespaces whose default route isn't the veth, through a masqueraded forward and through one the namespace routes back. A forward with neither fails. Masquerading applies to one forward only, a connection from another namespace to the forwarded service keeps its address, a host port can be forwarded from another interface or only one host address, and the ports are open on the veth only. |

### NixOS's own tests, in a namespace

NixOS has its own VM tests for its networking options: addresses, routes, VLANs, bonds, tunnels, the firewall, NAT and more. This repository runs them with each machine's networking moved into a namespace. Their scripts keep every line as written: the harness only adds to them. A pass means the options the test checks behave in a namespace as they do on a host, judged by NixOS's own standard. Because these tests cover NixOS's options, this repository's own tests only need to cover what it adds. See [Upstream tests](upstream.md).

Each test, or each variant of one, is a **case**.

## Expectations

Every upstream case has an expectation, which is written down before it runs: whether it should work in a namespace, and if not, why. Each expectation exists so that nothing is hidden, either by leaving a case out or by counting a failure as a pass.

| Expectation | Means | Why it exists |
|---|---|---|
| **works** | Expected to work: its test should pass. | |
| **unsupported** | Expected not to work, because the module warns that its configuration can't work in a namespace: its test should fail. | Without it, a case that uses unsupported configuration would have to be left out, hiding that the option doesn't work. Instead it runs, and its test must fail. If a change makes it pass, the run fails and the expectation has to be revisited, so a warning can't outlive its cause. |
| **known-issue** | Expected not to work, for a reason the module can't see in the configuration, usually something the test script itself does: its test should fail. | Some problems don't show in the configuration, so the module can't warn about them. The case records what the test checks and why that can't work, written for users like a warning. These are kept rare: a problem the configuration shows is better caught by a warning, because users get it too. |
| **works-anyway** | Expected to work, although the module warns about part of its configuration: its test should pass. | Sometimes a warning is about configuration the test never checks, such as an interface the test configures but never uses. Without this expectation, the case would count as unsupported, and the options it does check would lose their credit. The case records what it checks, and which warnings don't affect that. The warnings still stand for users. |
| **untriaged** | Not worked through yet, so not run. | It's listed anyway, so that coverage shows which options aren't tested yet, rather than leaving them out. It isn't run because its problems haven't been sorted into the expectations above yet. |

This repository's own tests are always expected to work.

Expectations are checked against the module whenever the tests are evaluated. A case marked works that the module warns about, or a case marked unsupported that it no longer warns about, fails evaluation. So a change to the module can't silently change what an expectation means.

## Test results

Each time the tests run, a case's test ends in one of four ways:

- **passed**: the test ran, and every check in its script succeeded.
- **failed**: the test ran and didn't succeed: a check failed, a VM didn't boot, or it ran out of time.
- **errors**: the test never started, because it couldn't be built or evaluated.
- **didn't run**: the case is untriaged, its tests haven't run since it was added, or the machine that ran them had no KVM.

The [results](https://allen-liaoo.github.io/netns-nixos/testing/results/) displays the test result together with its expectation for each case, from *expected (pass)* to *unexpected (errors)*.

## Running the tests

To run them yourself (VM tests need KVM):

```console
$ nix flake check                                              # this repository's tests and the passing upstream cases
$ nix build -L .#upstreamTests.cases.networking.scripted.ipip  # one upstream case
$ nix run .#run-set -- upstream nat                            # a set of cases, compared with their expectations
```

To look into a test without running it, or to drive one by hand:

```console
$ nix eval --json .#upstreamTests.explain.networking.scripted.ipip              # per machine: the interfaces moved into the namespace, and the services in it and attached to it
$ nix eval --json .#upstreamTests.adjustments.firewall                          # the adjustments a case runs with
$ nix eval --json '.#upstreamTests.triaged."networking.scripted.link".reasons'  # why a case is expected not to work
$ nix eval --json .#checks.x86_64-linux.netns-eval.steps                        # each evaluation check, and whether it passes
$ nix eval --json .#testSuites.upstream --apply builtins.attrNames              # the sets run-set takes
$ nix run .#upstreamTests.cases.networking.scripted.ipip.driverInteractive      # start a test's VMs and drive them from a Python shell
```

The [catalog](coverage.md#the-catalog) lists the options each case sets.
