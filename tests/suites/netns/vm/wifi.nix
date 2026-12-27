# VM test of a Wi-Fi interface moved into a namespace, with simulated radios
# (mac80211_hwsim): wlan0 is an access point on the host, and wlan1 is moved
# into uplink, where the host's wpa_supplicant runs as an attached service.
#   - boot: wlan1's phy is in the namespace, and the attached wpa_supplicant
#     associates and reaches the access point;
#   - move unit: when it stops, wlan1's phy returns to the host while the
#     namespace stays up, and wpa_supplicant stops with it. When it starts
#     again, wpa_supplicant reconnects;
#   - stop: wlan1's phy returns to the host with the namespace.
{
  pkgs,
  module,
}:
let
  password = "netns-wifi-test";
in
pkgs.testers.runNixOSTest {
  name = "netns-wifi";

  nodes.machine =
    { lib, ... }:
    {
      imports = [ module ];

      boot.kernelModules = [ "mac80211_hwsim" ];
      environment.systemPackages = [
        pkgs.iw
        pkgs.wpa_supplicant
      ];

      # The access point, on the host.
      services.hostapd = {
        enable = true;
        radios.wlan0 = {
          band = "2g";
          channel = 6;
          countryCode = "US";
          networks.wlan0 = {
            ssid = "netns-test";
            authentication = {
              mode = "wpa2-sha256";
              wpaPassword = password;
            };
          };
        };
      };
      networking.interfaces.wlan0.ipv4.addresses = [
        {
          address = "192.168.77.1";
          prefixLength = 24;
        }
      ];

      # The station: the host's wpa_supplicant, run in uplink.
      networking.wireless = {
        # qemu-vm.nix turns Wi-Fi off with mkVMOverride.
        enable = lib.mkOverride 0 true;
        userControlled = true;
        interfaces = [ "wlan1" ];
        networks.netns-test = {
          psk = password;
          authProtocols = [ "WPA-PSK-SHA256" ];
        };
      };
      systemd.services.wpa_supplicant-wlan1.networkNamespace = "uplink";

      networking.namespaces.uplink = {
        interfaces = [ "wlan1" ];
        config.networking.interfaces.wlan1.ipv4.addresses = [
          {
            address = "192.168.77.2";
            prefixLength = 24;
          }
        ];
      };
    };

  testScript = ''
    def state(unit: str) -> str:
        return machine.succeed(f"systemctl is-active {unit} || true").strip()


    def connected() -> None:
        machine.wait_for_unit("wpa_supplicant-wlan1.service")
        pid = machine.succeed("systemctl show -P MainPID wpa_supplicant-wlan1").strip()
        assert machine.succeed(f"ip netns identify {pid}").strip() == "uplink", "wpa_supplicant isn't in netns uplink"
        machine.wait_until_succeeds("wpa_cli -i wlan1 status | grep -q wpa_state=COMPLETED")
        machine.wait_until_succeeds("ip netns exec uplink ping -c1 -W1 192.168.77.1")


    machine.start()

    with subtest("boot: wlan1's phy is in the namespace, and wpa_supplicant connects"):
        machine.wait_for_unit("netns-uplink.target")
        machine.fail("ip link show dev wlan1")
        machine.succeed("ip -n uplink link show dev wlan1")
        connected()

    with subtest("move unit: wlan1's phy returns while the namespace stays up, then comes back"):
        machine.succeed("systemctl stop netns-uplink-move-wlan1.service")
        assert state("netns@uplink.service") == "active", "the namespace stopped too"
        machine.succeed("ip link show dev wlan1")
        assert state("wpa_supplicant-wlan1.service") == "inactive", "wpa_supplicant kept running without wlan1"
        machine.succeed("systemctl start netns-uplink-move-wlan1.service wpa_supplicant-wlan1.service")
        machine.fail("ip link show dev wlan1")
        connected()

    with subtest("stop: wlan1's phy returns to the host with the namespace"):
        machine.succeed("systemctl stop netns@uplink.service")
        machine.fail("test -e /run/netns/uplink")
        machine.succeed("ip link show dev wlan1")
  '';
}
