# Testing

This page explains the three kinds of test this module has, what each of NixOS's own tests is expected to do in a namespace, and how a test's result compares with that expectation. Together, they tell you how far you can trust the module with a given configuration. [Upstream tests](upstream.md) explains how NixOS's own tests run in a namespace, and [Coverage](coverage.md) explains how the results add up for each option.

## Kinds of test

**Evaluation checks** evaluate a host's configuration without booting it. They show that the right services move into the namespace, and that configuration that can't work gets an assertion or a warning. They're fast, so they cover many configurations, but they can't show that anything works when it runs.

**This repository's VM tests** boot virtual machines and check what this module adds to NixOS, such as attached services, DNS and the namespace's lifecycle. NixOS's own tests can't cover these, because none of them exists in NixOS.

**NixOS's own tests** check NixOS's networking options, such as addresses, VLANs, tunnels, the firewall and NAT. This repository runs them with each machine's networking moved into a namespace, and with every line of their scripts kept as written. A pass means that the options the test checks behave in a namespace as they do on a host. See [Upstream tests](upstream.md). Each of these tests, or each variant of one, is called a **case**.

## Expectations

Every upstream case has an expectation, written down before the case runs. The expectation says whether the case should work in a namespace, and if not, why. Expectations exist so that no failure is hidden, either by leaving a case out or by counting its failure as a pass.

| Expectation | Means | Why it exists |
|---|---|---|
| **works** | The case's test should pass. | |
| **unsupported** | The module warns that the case's configuration can't work in a namespace, so its test should fail. | It keeps a case with unsupported configuration in the results, instead of leaving the case out. The case lists the exact warnings it gets, so a case that gets another warning, or loses one, is noticed. If the case starts passing, the run fails, so the warning gets revisited. |
| **rejected** | The module refuses the case's configuration with an assertion, so its test can't be evaluated and never runs. | Like unsupported, it keeps the case in the results. The case lists the exact assertions it fails, so a case that starts failing another assertion, or none, is noticed. |
| **known-issue** | The case can't work, for a reason the module can't see in its configuration, usually something the test script does. Its test should fail. | The case records what its test checks and why that can't work. Known issues are kept rare, because a problem that the configuration shows is better caught by a warning or an assertion, which users get too. |
| **works-anyway** | The module warns about part of the case's configuration, but its test should pass. | A warning can be about configuration the test never checks, such as an interface it never uses. Without this expectation, the options the case does check would lose their credit. The case records which warnings don't affect what it checks. |
| **untriaged** | The case's problems haven't been worked through yet, so it doesn't run. | It's listed anyway, so that coverage shows which options aren't tested yet. |

This repository's own tests are always expected to work.

The expectations are checked whenever the tests are evaluated. Evaluation fails if a case marked works gets a warning, if a case marked unsupported or known-issue doesn't get exactly the warnings it lists, if a works-anyway case's warnings change, or if a case marked rejected doesn't fail exactly the assertions it lists. A case with another expectation that fails an assertion can't be built, so its run shows an unexpected error. It also fails when a NixOS update adds a test that isn't listed yet, even as untriaged. So a change to the module or to NixOS can't silently change what an expectation means.

## Test results

Each run of a case's test ends in one of four results:

- **passed**: the test ran, and every check in its script succeeded.
- **failed**: the test ran, but a check failed, a VM didn't boot, or the test ran out of time.
- **errors**: the test never started, because it couldn't be evaluated or built. This is the expected result for a rejected case.
- **didn't run**: the case is untriaged, its test hasn't run since the case was added, or the machine that ran the tests had no KVM.

The [results page](https://allen-liaoo.github.io/netns-nixos/design/testing/results/) shows each case's result next to its expectation, from *expected (pass)* to *unexpected (errors)*.

## Running the tests

To run the tests yourself, use these commands. VM tests need KVM.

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
