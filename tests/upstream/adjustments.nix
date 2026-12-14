# Adjustments: the only changes the harness (default.nix) makes to upstream
# test nodes, beyond running their networking in a namespace. An adjustment
# leaves a test's subject (its assertions, and the options they check)
# unchanged: it's a workaround users are told about, or infrastructure around
# the subject. Test scripts are never changed. This file is the one place
# that defines them: the kinds, their plumbing, and every adjustment.
#
# Each adjustment has:
#   kind: its mechanism, one of `kinds` below, which decides where the action
#     applies and which arguments it gets.
#   cases: the ids of the cases it applies to (see default.nix). A case is
#     listed only where, without the adjustment, it fails or the module
#     reports it unsupported, so the record means "needed"; rerunning a case
#     without its adjustments shows whether that still holds.
#   description: shown to users with the coverage of every case that runs
#     with it, so it says what a user has to do.
#   the kind's own fields: `action`, a NixOS module, or `nics`, a list of
#     interface names.
#
# The harness reads `of case`: the adjustments the case runs with, by id,
# each placed by its kind as { host ? <module>, nics ? [ <name> ] }.
{ lib }:
let
  harvest = import ../../modules/netns/lib/harvest.nix { inherit lib; };

  kinds = {
    # Host config the namespace's networking needs, which users must provide
    # on the host themselves: non-networking config the module doesn't
    # change (users, kernel modules), or settings that only work on the host
    # (a moved NIC's MTU). The action is added to the host side of every node
    # in a namespace.
    host-requirement = adj: { host = adj.action; };

    # NICs the namespace's configuration uses beyond the test network, which
    # users list in networking.namespaces.<name>.interfaces like any NIC. The
    # harness moves them into the namespace with the test NICs.
    namespace-nics = adj: { inherit (adj) nics; };
  };

  adjustments = {
    host-users = {
      kind = "host-requirement";
      # Without dhcpcd's user, the namespace's dhcpcd fails (217/USER), and the
      # module reports the configuration unsupported. The scripted DHCP cases
      # and macvlan need its lease; the rest only run it, through NixOS's
      # default useDHCP. Expected failures get it too, so their reasons show
      # only what makes them fail.
      cases = [
        "firewall"
        "firewall-firewalld"
        "firewall-nftables"
        "hostname.explicitDomain"
        "hostname.noExplicitDomain"
        "ipv6"
        "networking.scripted.dhcpDefault"
        "networking.scripted.dhcpHostname"
        "networking.scripted.dhcpOneIf"
        "networking.scripted.dhcpReadGroup"
        "networking.scripted.dhcpSimple"
        "networking.scripted.macvlan"
        "networking.scripted.naughtyInterfaceNames"
        "networking.scripted.privacy"
        "networking.scripted.wlanInterface"
        "networkingProxy"
      ];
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
      cases = [
        "networking.scripted.fou"
        "networking.scripted.sit-fou"
      ];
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

    host-tools = {
      kind = "host-requirement";
      # The test scripts run the namespace's networking tools: `dhcpcd -U`,
      # `iptables -P FORWARD DROP`.
      cases = [
        "nat.firewall"
        "nat.standalone"
        "networking.scripted.dhcpReadGroup"
      ];
      description = ''
        Adds the tools the namespace's networking comes with (dhcpcd, iptables, nft, ...) to the
        host's environment.systemPackages, so commands run in the namespace from the host (services
        attached with networkNamespace, ip netns exec) find them. Upstream's networking modules add
        them only in the namespace's configuration; the module's warning lists the ones the host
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
      cases = [
        "firewall"
        "firewall-nftables"
      ];
      description = ''
        Runs a firewall on the host with the namespace's backend (networking.firewall.enable, and
        networking.nftables.enable as in the namespace). The test uses nixos-firewall-tool, a
        command that opens firewall ports temporarily (nixos-firewall-tool open tcp 80). It's
        installed by the host's firewall, and picks iptables or nftables from the host's systemd
        units (firewall.service or nftables.service), so run in the namespace, it only works when
        the host's firewall uses the namespace's backend. The namespace's firewall itself works
        with any host firewall, or none.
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

    move-eth0 = {
      kind = "namespace-nics";
      # The upstream nodes' networking config uses eth0: vlan's nodes put a
      # VLAN on it (networking.vlans.vlan.interface), and routes' node gives
      # it addresses and routes (networking.interfaces.eth0). That config is
      # the namespace's, where nothing creates eth0 without this, so the module
      # reports it unsupported.
      cases = [
        "networking.scripted.routes"
        "networking.scripted.vlan"
      ];
      description = ''
        Moves eth0 into the namespace too (networking.namespaces.<name>.interfaces), as a user lists
        every NIC the namespace's configuration uses. eth0 is the VM's own uplink (QEMU's user-mode
        NAT), not part of the test network, so the harness leaves it on the host; this test's nodes
        use it in their networking configuration (networking.vlans, networking.interfaces).
      '';
      nics = [ "eth0" ];
    };

    host-nic-mtu = {
      kind = "host-requirement";
      # The test checks enp1s0's MTU, set only in the namespace's
      # configuration, which the module reports unsupported.
      cases = [ "networking.scripted.dhcpOneIf" ];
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
in
{
  inherit adjustments;
  of =
    case:
    lib.mapAttrs (_: a: kinds.${a.kind} a) (lib.filterAttrs (_: a: lib.elem case a.cases) adjustments);
}
