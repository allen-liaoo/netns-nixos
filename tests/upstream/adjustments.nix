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
#   action: a NixOS module, in the form the kind expects.
#
# The harness reads `of case`: the adjustments the case runs with, by id,
# each placed by its kind as { host ? <module> }.
{ lib }:
let
  kinds = {
    # Host config the namespace's networking needs, which users must provide
    # on the host themselves (the module doesn't change the host's
    # non-networking config). The action is added to the host side of every
    # node in a namespace.
    host-requirement = adj: { host = adj.action; };
  };

  adjustments = {
    host-users = {
      kind = "host-requirement";
      # Without dhcpcd's user, the namespace's dhcpcd fails (217/USER), and the
      # module reports the configuration unsupported. The first three need
      # its lease; the last two only run it.
      cases = [
        "networking.scripted.dhcpDefault"
        "networking.scripted.dhcpReadGroup"
        "networking.scripted.macvlan"
        "networking.scripted.naughtyInterfaceNames"
        "networking.scripted.privacy"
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
      # The test script runs `dhcpcd -U`.
      cases = [ "networking.scripted.dhcpReadGroup" ];
      description = ''
        Adds dhcpcd to the host's environment.systemPackages, so commands run in the namespace from
        the host (services attached with networkNamespace, ip netns exec) find it. Upstream's dhcpcd
        module adds it only in the namespace's configuration.
      '';
      action =
        { pkgs, ... }:
        {
          environment.systemPackages = [ pkgs.dhcpcd ];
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
