# VM test of a NixOS container in a namespace (containers.<name>.networkNamespaceName):
#   - the container runs in the namespace, with its interfaces and DNS;
#   - it stops with the namespace, and comes back in the new one.
{
  pkgs,
  module,
}:
pkgs.testers.runNixOSTest {
  name = "netns-containers";

  nodes.machine = {
    imports = [ module ];

    networking.veths.vpn = {
      vpn.interface = "ve-vpn";
      _host.interface = "ve-vpn-host";
    };
    networking.namespaces.vpn = {
      config = {
        networking.interfaces.ve-vpn.ipv4.addresses = [
          {
            address = "10.250.0.2";
            prefixLength = 30;
          }
        ];
        networking.nameservers = [ "10.250.0.53" ];
      };
    };

    containers.ct = {
      networkNamespaceName = "vpn";
      autoStart = true;
      config = {
        system.stateVersion = "26.11";
        # It would replace vpn's rules in the network stack they share.
        networking.firewall.enable = false;
      };
    };
  };

  testScript = ''
    def ns_of_container() -> str:
        leader = machine.succeed("machinectl show ct -p Leader --value").strip()
        return machine.succeed(f"ip netns identify {leader}").strip()


    machine.start()
    machine.wait_for_unit("netns-vpn.target")
    machine.wait_for_unit("container@ct.service")

    with subtest("the container runs in the namespace, with its interfaces"):
        assert ns_of_container() == "vpn", "ct isn't in netns vpn"
        links = machine.succeed("nixos-container run ct -- ip -br link")
        assert "ve-vpn" in links, f"ct doesn't see vpn's veth: {links}"
        assert "eth1" not in links, f"ct sees the host's eth1: {links}"

    with subtest("the container uses the namespace's DNS"):
        resolv = machine.succeed("nixos-container run ct -- cat /etc/resolv.conf")
        assert "nameserver 10.250.0.53" in resolv, f"ct doesn't use vpn's nameserver: {resolv}"

    with subtest("the container stops with the namespace and comes back in the new one"):
        machine.succeed("systemctl stop netns@vpn.service")
        state = machine.succeed("systemctl is-active container@ct.service || true").strip()
        assert state != "active", "ct kept running without its namespace"
        machine.succeed("systemctl start netns-vpn.target container@ct.service")
        machine.wait_for_unit("container@ct.service")
        assert ns_of_container() == "vpn", "ct isn't in the new netns vpn"
  '';
}
