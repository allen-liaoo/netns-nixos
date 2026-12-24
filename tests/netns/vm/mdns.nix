# VM test of mDNS (.local) names for services in a namespace. One machine,
# with two answers for foo.local:
#   - the host's: avahi publishes it, and the host resolves it through nss-mdns
#     (services.avahi.nssmdns4), which on NixOS only nsncd can load;
#   - the namespace's: a dnsmasq on 10.253.0.2, attached to the namespace, set
#     in the namespace's `nameservers`.
# Units in the namespace, harvested or attached, must get the namespace's
# answer through glibc: the namespace's nsncd has no mdns module. Talking to
# avahi's socket directly still reaches the host's avahi, which the module
# can't hide; the test asserts that, as a known limitation.
{
  pkgs,
  module,
}:
pkgs.testers.runNixOSTest {
  name = "netns-mdns";

  nodes.machine =
    { lib, pkgs, ... }:
    {
      imports = [ module ];

      services.avahi = {
        enable = true;
        nssmdns4 = true;
        # avahi-publish below; NixOS refuses client publishing otherwise.
        publish = {
          enable = true;
          userServices = true;
        };
      };
      systemd.services.publish-foo = {
        wantedBy = [ "multi-user.target" ];
        after = [ "avahi-daemon.service" ];
        requires = [ "avahi-daemon.service" ];
        serviceConfig.ExecStart = "${pkgs.avahi}/bin/avahi-publish -a -R foo.local 198.51.100.20";
      };

      networking.interfaces.ve-mdns-host.ipv4.addresses = [
        {
          address = "10.253.0.1";
          prefixLength = 30;
        }
      ];
      networking.veths.mdns = {
        mdns.interface = "ve-mdns";
        _host.interface = "ve-mdns-host";
      };
      networking.namespaces.mdns = {
        config = {
          # A harvested unit that looks foo.local up through glibc when the
          # test asks it to.
          networking.localCommands = ''
            if [ -e /run/harvested-lookup-now ]; then
              ${pkgs.getent}/bin/getent hosts foo.local > /run/harvested-lookup || true
            fi
          '';
          networking.interfaces.ve-mdns.ipv4.addresses = [
            {
              address = "10.253.0.2";
              prefixLength = 30;
            }
          ];
          networking.nameservers = [ "10.253.0.2" ];
        };
      };
      systemd.services.ns-dns = {
        wantedBy = [ "multi-user.target" ];
        networkNamespace = "mdns";
        serviceConfig.ExecStart = lib.escapeShellArgs [
          "${pkgs.dnsmasq}/bin/dnsmasq"
          "--keep-in-foreground"
          "--log-facility=-"
          "--no-resolv"
          "--no-hosts"
          "--bind-interfaces"
          "--listen-address=10.253.0.2"
          "--local=/local/"
          "--address=/foo.local/192.0.2.20"
        ];
      };

      # The test script runs its lookups in this service's mount and network
      # namespaces, where it sees what an attached service sees.
      systemd.services.client = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        networkNamespace = "mdns";
      };
    };

  testScript = ''
    def in_client(command: str) -> str:
        pid = machine.succeed("systemctl show -P MainPID client.service").strip()
        return machine.succeed(f"nsenter -t {pid} -m -n -- {command}").strip()


    def harvested_lookup() -> list:
        machine.succeed("touch /run/harvested-lookup-now")
        machine.succeed("systemctl restart netns-mdns-network-local-commands.service")
        return machine.succeed("cat /run/harvested-lookup; rm -f /run/harvested-lookup*").split()


    machine.start()
    for unit in ["netns-mdns.target", "netns-mdns-nsncd.service", "ns-dns.service", "publish-foo.service", "client.service"]:
        machine.wait_for_unit(unit)

    with subtest("the host resolves foo.local through avahi"):
        machine.wait_until_succeeds("getent hosts foo.local | grep -w 198.51.100.20")

    with subtest("an attached service's glibc lookups don't reach the host's avahi"):
        got = in_client("sh -c 'getent hosts foo.local || true'").split()
        assert got[:1] == ["192.0.2.20"], f"attached service resolved foo.local to {got}"

    with subtest("a harvested service's glibc lookups don't reach the host's avahi"):
        got = harvested_lookup()
        assert got[:1] == ["192.0.2.20"], f"harvested service resolved foo.local to {got}"

    with subtest("a known leak: avahi's own socket reaches the host's avahi"):
        # avahi-daemon's socket is a file, so a client in the namespace that
        # talks to it directly (avahi-resolve, avahi-browse) gets the host's
        # avahi, which resolves on the host's network. The module can't hide
        # it. If it ever stops leaking, update the docs.
        out = in_client("${pkgs.avahi}/bin/avahi-resolve -4 -n foo.local")
        assert "198.51.100.20" in out, f"expected the host's answer from avahi, got: {out}"
  '';
}
