# Coverage

This page explains how the tests are matched to the options they set, and what an option's coverage tells you. The [results page](https://allen-liaoo.github.io/netns-nixos/design/testing/results/) lists every option's coverage and every case.

## The catalog

The catalog ([`tests/catalog.json`](../../../tests/catalog.json)) lists every case: each upstream test in [`cases.nix`](../../../tests/suites/upstream/cases.nix), including the untriaged ones, and each of this repository's tests. For each case, the catalog records:

- the files the case's configuration comes from;
- the options its configuration sets;
- its expectation, with the reasons if it's expected not to work;
- for an upstream case, the adjustments it runs with.

The catalog is generated, and it's committed so that changes to it show up in review. CI fails if the committed catalog doesn't match a freshly generated one, so the catalog can't fall behind the tests, the module or the pinned version of NixOS.

## Options covered by a case

The catalog reads the options from each case's configuration as written, without evaluating it. It records two groups of options:

- **Namespace options**: the `networking.*` options set in a namespace's configuration. For an upstream case, these are the networking options of each test machine, which the harness moves into a namespace. Options that NixOS's test framework sets for every test, such as the test network's addresses, aren't counted.
- **This module's options**: the options this repository adds, such as `networking.veths` or `systemd.services.<name>.networkNamespace`.

The host's own networking options aren't recorded, because they're plain NixOS, which this module doesn't change.

Reading configuration without evaluating it has two limits:

- **Values aren't recorded.** `networking.useNetworkd = true` and `networking.useNetworkd = false` count as the same option.
- **A shorthand counts as the option itself.** `networking.defaultGateway = "10.0.0.1"` counts as `networking.defaultGateway`, not as its `address` sub-option.

## An option's coverage

The tests run in four suites, each in its own CI workflow: this module's tests, the extras module's tests, the examples' tests, and the upstream cases. A suite runs only when something it depends on changes, so the latest results of different suites can come from different commits. Coverage joins the catalog with each suite's latest results, and records the commit each suite ran at, and when.

For each option, coverage lists the cases that set it, with each case's expectation and result. The option's score is the share of the triaged cases setting it whose result was expected: a case expected to work that passed, or a case expected not to work that failed. With its score, the option falls into one of four groups:

- **Supported**: the score is over 90%, and a case expected to work sets the option. If that case ran with adjustments, the option works with those adjustments, which the case lists.
- **Failing**: the score is 90% or less.
- **Not supported**: only cases expected not to work set the option. Their reasons say why they don't work, and a reason may be about another option the case sets.
- **Untested**: no case sets the option, or only untriaged cases do.

Every option is listed, including those that no case sets, so the gaps show as clearly as what's covered.

CI updates the coverage after each suite runs on `main`, and keeps its history on the [`coverage-data`](https://github.com/allen-liaoo/netns-nixos/tree/coverage-data) branch.
