# VM test of an implementation of examples/isolating-services, with the
# scenario in its services.nix: a may open connections to b, c and the LAN,
# b to c, and c to no one. Each namespace answers connections on port 80, and
# so does a machine on the LAN.
{
  name,
  implementation,
}:
{
  pkgs,
  module,
}:
let
  answer = pkgs: "${pkgs.socat}/bin/socat TCP-LISTEN:80,fork,reuseaddr SYSTEM:'echo hello'";
in
pkgs.testers.runNixOSTest {
  name = "examples-isolating-services-${name}";

  nodes.lan =
    { pkgs, ... }:
    {
      virtualisation.vlans = [ 1 ];
      networking.firewall.allowedTCPPorts = [ 80 ];
      systemd.services.answer = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = answer pkgs;
      };
    };

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [
        module
        implementation
        ../../../../examples/isolating-services/services.nix
      ];

      environment.systemPackages = [
        pkgs.socat
        pkgs.nftables
      ];
      # The LAN, 192.168.1.0/24 in services.nix
      virtualisation.vlans = [ 1 ];

      # A service in each namespace, answering on the port services.nix opens
      systemd.services = lib.genAttrs' [ "a" "b" "c" ] (
        ns:
        lib.nameValuePair "answer-${ns}" {
          wantedBy = [ "multi-user.target" ];
          networkNamespace = ns;
          serviceConfig.ExecStart = answer pkgs;
        }
      );
    };

  testScript =
    { nodes, ... }:
    let
      addresses = nodes.machine.isolation.addresses // {
        lan = nodes.lan.networking.primaryIPAddress;
      };
    in
    ''
      import json

      addresses = json.loads('${builtins.toJSON addresses}')


      def connect(source: str, target: str) -> str:
          return f"ip netns exec {source} socat -u TCP:{addresses[target]}:80,connect-timeout=3 STDOUT"


      start_all()
      lan.wait_for_unit("answer.service")
      # Every namespace is up, including those no answer service is attached
      # to, such as a router: multi-user.target is ordered after each
      # namespace's target, which it wants.
      machine.wait_for_unit("multi-user.target")
      for ns in ["a", "b", "c"]:
          machine.wait_for_unit(f"answer-{ns}.service")

      allowed = [("a", "b"), ("a", "c"), ("a", "lan"), ("b", "c")]
      for source in ["a", "b", "c"]:
          for target in ["a", "b", "c", "lan"]:
              if source == target:
                  continue
              if (source, target) in allowed:
                  with subtest(f"{source} can open a connection to {target}"):
                      machine.succeed(connect(source, target))
              else:
                  with subtest(f"{source} can't open a connection to {target}"):
                      machine.fail(connect(source, target))
    '';
}
