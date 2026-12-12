# VM test of name resolution for services attached to a namespace. One
# machine, with two resolvers that give different answers for the same
# names:
#   - the host's: systemd-resolved, forwarding to a dnsmasq on 127.0.0.1;
#   - the namespace's: a dnsmasq on 10.252.0.2, attached to the namespace,
#     set in the namespace's `nameservers`.
# An attached client must get the namespace's answers, both through glibc
# (via nsncd, the default) and from a resolver that reads /etc/resolv.conf
# itself (dig), and none of its queries may reach the host's resolver.
{
  pkgs,
  module,
}:
pkgs.testers.runNixOSTest {
  name = "netns-dns";

  nodes.machine =
    { lib, pkgs, ... }:
    let
      dnsmasq = addr: answers: {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = lib.escapeShellArgs (
          [
            "${pkgs.dnsmasq}/bin/dnsmasq"
            "--keep-in-foreground"
            "--log-facility=-"
            "--log-queries"
            "--no-resolv"
            "--no-hosts"
            "--bind-interfaces"
            "--listen-address=${addr}"
            # Answer .test names without an upstream: no REFUSED for AAAA.
            "--local=/test/"
          ]
          ++ map (a: "--address=${a}") answers
        );
      };
    in
    {
      imports = [ module ];

      environment.systemPackages = [ pkgs.dig ];

      services.resolved.enable = true;
      networking.nameservers = [ "127.0.0.1" ];
      systemd.services.host-dns = dnsmasq "127.0.0.1" [
        "/foo.test/198.51.100.10"
        "/bar.lab.test/198.51.100.11"
      ];

      networking.interfaces.ve-dns-host.ipv4.addresses = [
        {
          address = "10.252.0.1";
          prefixLength = 30;
        }
      ];
      networking.namespaces.dns = {
        veths.ve-dns.peer.name = "ve-dns-host";
        config = {
          networking.interfaces.ve-dns.ipv4.addresses = [
            {
              address = "10.252.0.2";
              prefixLength = 30;
            }
          ];
          networking.nameservers = [ "10.252.0.2" ];
          networking.search = [ "lab.test" ];
        };
      };
      systemd.services.ns-dns =
        dnsmasq "10.252.0.2" [
          "/foo.test/192.0.2.10"
          "/bar.lab.test/192.0.2.11"
        ]
        // {
          networkNamespace = "dns";
        };

      # The test script runs its lookups in this service's mount and network
      # namespaces, where it sees what an attached service sees.
      systemd.services.client = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${pkgs.coreutils}/bin/sleep infinity";
        networkNamespace = "dns";
      };
    };

  testScript = ''
    def in_client(command: str) -> str:
        pid = machine.succeed("systemctl show -P MainPID client.service").strip()
        return machine.succeed(f"nsenter -t {pid} -m -n -- {command}").strip()


    def resolves(command: str, expected: str) -> None:
        got = in_client(command).split()
        assert got[:1] == [expected], f"{command}: got {got}, expected {expected}"


    def queries(unit: str) -> str:
        return machine.succeed(f"journalctl -o cat -u {unit} | grep 'query\\[' || true")


    machine.start()
    for unit in ["netns-dns-online.target", "netns-dns-nsncd.service", "ns-dns.service", "host-dns.service", "client.service"]:
        machine.wait_for_unit(unit)

    with subtest("the attached service sees the namespace's resolv.conf"):
        resolv = in_client("cat /etc/resolv.conf")
        assert resolv == "search lab.test\nnameserver 10.252.0.2", f"attached service's resolv.conf:\n{resolv}"
        machine.succeed("grep -w 127.0.0.53 /etc/resolv.conf")

    with subtest("glibc lookups go through the namespace's nsncd and resolver"):
        resolves("getent hosts foo.test", "192.0.2.10")
        resolves("getent hosts bar", "192.0.2.11")

    with subtest("a resolver that reads resolv.conf itself uses the namespace's"):
        resolves("dig +short foo.test A", "192.0.2.10")
        resolves("dig +short +search bar A", "192.0.2.11")

    with subtest("no query leaks to the host's resolver"):
        assert "foo.test" in queries("ns-dns.service")
        leaked = queries("host-dns.service")
        assert not leaked, f"the host's resolver got queries:\n{leaked}"

    with subtest("the host still uses its own resolver"):
        machine.wait_until_succeeds("getent hosts foo.test | grep -w 198.51.100.10")
        assert "foo.test" in queries("host-dns.service")
  '';
}
