# Coverage

This page explains how the tests are matched to the options they cover, and what an option's coverage tells you. An option is supported when a test that sets it passes. An option no test sets is untested, whatever it's expected to do. The [results](https://allen-liaoo.github.io/netns-nixos/testing/results/) list every option's coverage and every case.

## The catalog

The catalog ([`tests/catalog.json`](../../tests/catalog.json)) lists every case: each upstream test in [`cases.nix`](../../tests/upstream/cases.nix), including untriaged ones, and each of this repository's tests. For each case it records:

- the files the case's configuration comes from;
- the options its configuration sets;
- its expectation, with the reasons if it's expected not to work;
- for an upstream case, the adjustments it runs with.

It's generated, and committed so changes to it show in review. CI fails if the committed catalog doesn't match a fresh generation, so it can't fall behind the tests, the module or the pinned NixOS.

## Which options a case sets

The options are read from each case's own configuration, as written, without building it. Two groups of options are recorded:

- **Namespace options**: `networking.*` options set in a namespace's configuration. For an upstream case, that's each node's own networking, which the harness puts in a namespace. Options the test framework sets for every test, such as the test network's addresses, aren't counted.
- **This module's options**: options this repository adds, such as `networking.namespaces.<name>.veths` or `systemd.services.<name>.networkNamespace`.

The host's own networking isn't recorded. It's plain NixOS, which this module doesn't change.

Reading configuration without building it has limits:

- **Values aren't recorded.** `networking.useNetworkd = true` and `= false` count as the same option.
- **Shorthands count as the option itself.** `networking.defaultGateway = "10.0.0.1"` counts as `networking.defaultGateway`, not as its `address` sub-option.

## An option's coverage

Coverage joins the catalog with the latest results of each suite. For each option, it lists the cases that set it, with each case's expectation and result.

An option's coverage is the share of the triaged cases that set it whose result was expected: a case expected to work that passed, or one expected not to work that failed.

- **Supported**: over 90%, and a case expected to work sets it. A case that ran with adjustments shows that the option works with those adjustments, which the case lists.
- **Failing**: 90% or less.
- **Not supported**: only cases expected not to work set it. A case's reasons say why it doesn't work, which may be about another option it sets.
- **Untested**: no case sets it, or only untriaged ones do.

Every option is listed, including those no case sets, so the gaps show as clearly as what's covered.

Each suite runs only when something it depends on changes, so the results of different suites can come from different commits. Coverage records each suite's commit and when it ran.

CI updates the coverage after each suite's run on `main`, and keeps its history on the [`coverage-data`](https://github.com/allen-liaoo/netns-nixos/tree/coverage-data) branch.
