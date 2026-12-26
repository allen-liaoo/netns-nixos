# Adjustments: the only changes the harness (default.nix) makes to upstream
# test nodes, beyond running their networking in a namespace. An adjustment
# leaves a test's subject (its assertions, and the options they check)
# unchanged. Test scripts are never changed. This file defines them: the
# kinds, their plumbing, and every adjustment. Which cases run with which is
# in cases.nix.
#
# Adjustments come in two sections:
#   user-facing: what a user of this module has to write too, for the same
#     configuration. docs/design/testing/upstream.md sends users here.
#   internal: needed only because of how the harness runs the test: the
#     test script drives the machine from a shell attached to the namespace,
#     and the harness splits each node into host and namespace by its own
#     rules. A user writing the same configuration doesn't need them.
# The section sets `internal`, which catalog.json and the results page carry.
#
# Each adjustment has:
#   kind: its mechanism, one of `kinds` below, which decides where the action
#     applies and which arguments it gets.
#   description: shown with the coverage of every case that runs with it.
#     A user-facing one says what a user has to do; an internal one, why the
#     test needs it and what (if anything) that means for users.
#   the kind's own fields: `action`, a NixOS module; `nics`, a list of
#     interface names; or `options`, networking.namespaces.<name> settings.
#
# A case lists an adjustment only where, without it, the case fails or the
# module reports it unsupported, so the record means "needed"; rerunning a
# case without its adjustments shows whether that still holds. Cases expected
# not to work get them too, so their reasons show only what makes them not
# work.
#
# The harness reads `place`: an adjustment placed by its kind, as
# { host ? <module>, nics ? [ <name> ], namespace ? <settings> }.
{ lib }:
let
  harvest = import ../../../modules/netns/lib/harvest.nix { inherit lib; };

  kinds = {
    # Host config: non-networking config the module doesn't change (users,
    # kernel modules, packages), or settings that only work on the host (a
    # moved NIC's MTU). The action is added to the host side of every node
    # in a namespace.
    host-requirement = adj: { host = adj.action; };

    # NICs the namespace's configuration uses beyond the test network. The
    # harness moves them into the namespace with the test NICs.
    namespace-nics = adj: { inherit (adj) nics; };

    # Settings of the namespace itself (networking.namespaces.<name>), where
    # the default doesn't fit what the test does.
    namespace-option = adj: { namespace = adj.options; };
  };

  # User-facing adjustments.
  userFacing = {
    host-users = {
      kind = "host-requirement";
      # Without dhcpcd's user, the namespace's dhcpcd fails (217/USER), and the
      # module reports the configuration unsupported. The scripted DHCP cases
      # and macvlan need its lease; the rest only run it, through NixOS's
      # default useDHCP.
      description = ''
        Declares dhcpcd's user and group on the host. Upstream's dhcpcd module defines them only in
        the namespace's configuration, and the namespace's dhcpcd runs as that user.
      '';
      action =
        { ... }:
        {
          users.users.dhcpcd = {
            isSystemUser = true;
            group = "dhcpcd";
          };
          users.groups.dhcpcd = { };
        };
    };

    host-kernel-modules = {
      kind = "host-requirement";
      # fou endpoints fail with ENOENT without the fou module.
      description = ''
        Loads the fou kernel module on the host (boot.kernelModules): every namespace runs on the
        host's kernel, and fou doesn't load on demand. Upstream's networking module asks for it only
        in the namespace's configuration.
      '';
      action =
        { ... }:
        {
          boot.kernelModules = [ "fou" ];
        };
    };

    host-kernel-module-packages = {
      kind = "host-requirement";
      # AmneziaWG interfaces fail with "Unknown device type" without the
      # amneziawg module.
      description = ''
        Adds the kernel module packages the namespace's networking needs to the host
        (boot.extraModulePackages), such as amneziawg for AmneziaWG interfaces. Every namespace runs
        on the host's kernel, and upstream's networking modules add the packages only in the
        namespace's configuration. The module's warning names the ones the host lacks.
      '';
      action =
        { config, ... }:
        {
          boot.extraModulePackages = lib.concatMap (
            ns: lib.concatLists (harvest.networkingDefinitions ns.eval.options.boot.extraModulePackages)
          ) (lib.attrValues config.networking.namespaces);
        };
    };

    host-nic-mtu = {
      kind = "host-requirement";
      # The test checks enp1s0's MTU, set only in the namespace's
      # configuration, which the module reports unsupported.
      description = ''
        Sets enp1s0's MTU on the host too (networking.interfaces.enp1s0.mtu). enp1s0 is moved into
        the namespace, where the .link files that apply MTUs are dropped. On the host, root's udev
        applies it before the move, and the kernel keeps it.
      '';
      action =
        { ... }:
        {
          networking.interfaces.enp1s0.mtu = 1343;
        };
    };
  };

  # Internal adjustments.
  internal = {
    host-tools = {
      kind = "host-requirement";
      # The test scripts run the namespace's networking tools: `dhcpcd -U`,
      # `iptables -P FORWARD DROP`.
      description = ''
        Adds the tools the namespace's networking comes with (dhcpcd, iptables, nft, ...) to the
        host's environment.systemPackages. The test script runs them from its shell in the
        namespace, which uses the host's packages. Users who run them by hand (ip netns exec) need
        them on the host too, as for any command; the module's warning lists the ones the host
        lacks.
      '';
      action =
        { config, ... }:
        {
          environment.systemPackages = lib.concatMap (
            ns: lib.concatLists (harvest.networkingDefinitions ns.eval.options.environment.systemPackages)
          ) (lib.attrValues config.networking.namespaces);
        };
    };

    host-firewall = {
      kind = "host-requirement";
      # The test script runs `nixos-firewall-tool open tcp 80`. Without a
      # host firewall, the tool isn't installed; with the other backend, it
      # drives the wrong one and fails.
      description = ''
        Runs a firewall on the host with the namespace's backend (networking.firewall.enable, and
        networking.nftables.enable as in the namespace), so the test script's nixos-firewall-tool
        is installed and picks the namespace's backend. The tool picks it from the systemd units
        named firewall.service or nftables.service, which in the test are the namespace's
        firewall's, under its upstream name. On a user's host they're the host's own, so the tool
        doesn't drive the namespace's firewall reliably. The namespace's firewall itself works with
        any host firewall, or none.
      '';
      action =
        { config, lib, ... }:
        {
          networking.firewall.enable = true;
          networking.nftables.enable = lib.any (ns: ns.eval.config.networking.nftables.enable) (
            lib.attrValues config.networking.namespaces
          );
        };
    };

    host-nftables = {
      kind = "host-requirement";
      # Without it, the host's configuration also fails firewalld's own
      # assertion, besides the module's refusal of the firewalld backend.
      description = ''
        Enables nftables on the host (networking.nftables.enable), so the host passes firewalld's
        own assertion. The harness keeps the test's firewalld (services.firewalld, a service) on the
        host and puts its nftables setting (networking) in the namespace, but firewalld requires
        nftables where it runs. A user wouldn't split them so. The namespace's firewall settings
        still don't configure firewalld.
      '';
      action =
        { ... }:
        {
          networking.nftables.enable = true;
        };
    };

    firewall-not-required = {
      kind = "namespace-option";
      # The test script stops the namespace's firewall (firewall.nix:
      # stop_job; nat.nix: systemctl stop firewall or nftables) and keeps
      # driving the machine. Its test shell is attached to the namespace, so
      # with the firewall required, it stops too, and the test hangs.
      description = ''
        Lets services attached to the namespace keep running when its firewall stops
        (networking.namespaces.<name>.requireFirewall = false). The test stops the firewall and goes
        on using the machine through its shell, which the harness runs as a service attached to the
        namespace. A user's shell (ip netns exec) isn't bound to the firewall, so users don't need
        this.
      '';
      options = {
        requireFirewall = false;
      };
    };

    move-eth0 = {
      kind = "namespace-nics";
      # The upstream nodes' networking config uses eth0: vlan's nodes put a
      # VLAN on it (networking.vlans.vlan.interface), and routes' node gives
      # it addresses and routes (networking.interfaces.eth0). That config is
      # the namespace's, where nothing creates eth0 without this, so the module
      # reports it unsupported.
      description = ''
        Moves eth0 into the namespace too (networking.namespaces.<name>.interfaces). The harness
        moves only the test network's NICs, and eth0 is the VM's own uplink (QEMU's user-mode NAT),
        but this test's nodes use it in their networking configuration (networking.vlans,
        networking.interfaces). Users list every NIC their namespace uses anyway.
      '';
      nics = [ "eth0" ];
    };
  };

  withName =
    isInternal:
    lib.mapAttrs (
      name: a:
      a
      // {
        inherit name;
        internal = isInternal;
      }
    );
  both = lib.intersectLists (lib.attrNames userFacing) (lib.attrNames internal);
in
assert lib.assertMsg (both == [ ]) "adjustments both user-facing and internal: ${toString both}";
{
  adjustments = withName false userFacing // withName true internal;
  place = adj: kinds.${adj.kind} adj;
}
