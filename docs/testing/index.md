# Testing

This page explains how this module is tested, what each kind of test shows, and what a test's status means. Together they show how far you can trust the module with a given configuration. [Upstream tests](upstream.md) explains how NixOS's own tests run in a namespace, and [Coverage](coverage.md) explains which options the tests cover.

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
| [`port-forwards`](../../tests/extras/vm/port-forwards.nix) (extras) | A client on the LAN reaches services in namespaces whose default route isn't the veth, through a masqueraded forward and through one the namespace routes back. A forward with neither fails. Masquerading applies to one forward only, and the ports are open on the veth only. |

### NixOS's own tests, in a namespace

NixOS has its own VM tests for its networking options: addresses, routes, VLANs, bonds, tunnels, the firewall, NAT and more. This repository runs them with each machine's networking moved into a namespace. Their scripts keep every line as written: the harness only adds to them. A pass means the options the test checks behave in a namespace as they do on a host, judged by NixOS's own standard. Because these tests cover NixOS's options, this repository's own tests only need to cover what it adds. See [Upstream tests](upstream.md).

Each test, or each variant of one, is a **case**.

## Statuses

Every upstream case has a status, which is written down before it runs. A status is an expectation about the configuration, not a result: it says whether the case should pass, and if not, why. Each status exists so that nothing is hidden, either by leaving a case out or by counting a failure as a pass.

| Status | Means | Why it exists |
|---|---|---|
| **passing** | Expected to pass. | | 
| **failing** | Expected to fail, because the module warns that its configuration can't work in a namespace. | Without it, a case that uses unsupported configuration would have to be left out, hiding that the option doesn't work. Instead it runs, and must fail. If a change makes it pass, the build fails and the expectation has to be revisited, so a warning can't outlive its cause. |
| **known-fail** | Expected to fail for a reason the module can't see in the configuration, usually something the test script itself does. | Some failures don't show in the configuration, so the module can't warn about them. The case records what the test checks and why that can't work, written for users like a warning. These are kept rare: a problem the configuration shows is better caught by a warning, because users get it too. |
| **known-pass** | Expected to pass, although the module warns about part of its configuration. | Sometimes a warning is about configuration the test never checks, such as an interface the test configures but never uses. Without this status, the case would count as failing, and the options it does check would lose their credit. The case records what it checks, and which warnings don't affect that. The warnings still stand for users. |
| **untriaged** | Not worked through yet, so not run. | It's listed anyway, so that coverage shows which options aren't tested yet, rather than leaving them out. It isn't run because its failures haven't been sorted into the statuses above yet. |

This repository's own tests are always expected to pass.

Expectations are checked against the module whenever the tests are evaluated. A case marked passing that the module warns about, or a case marked failing that it no longer warns about, fails evaluation. So a change to the module can't silently change what a status means.

## Results

Each time a suite of tests runs (see below), every case that isn't untriaged gets a result:

- **passed** or **failed**: the test ran. For a failing or known-fail case, failed is the expected result.
- **error**: the test couldn't be built or evaluated.
- **not run**: untriaged, or its suite has no results yet.

A result that differs from the status fails the run. A VM test that doesn't do what was expected is run again, so a flaky test doesn't fail the run, but its result records each attempt, and a retried case is flagged.

## When the tests run

The tests are grouped into three **suites**: `netns` (this repository's tests of the main module), `netns-extras` (those of the extras module) and `upstream` (NixOS's tests). Each suite has a CI workflow, which runs on a push or pull request that changes something the suite depends on, and once a month. A suite that didn't need to run keeps its last results, so the results of different suites can come from different commits.

To run them yourself (VM tests need KVM):

```console
$ nix flake check                                              # this repository's tests and the passing upstream cases
$ nix build -L .#upstreamTests.cases.networking.scripted.ipip  # one upstream case
$ tests/lib/run-set.sh upstream nat                            # a set of cases, compared with their statuses
```
