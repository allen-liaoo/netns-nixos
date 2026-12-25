# The VPN Tunnel guide's whole configuration: Transmission in a namespace
# named wg, whose traffic to the internet goes only through a WireGuard
# tunnel. LAN clients reach the web interface through port 9091 on the host,
# and Transmission reaches a NAS on the LAN outside the tunnel. Each comment
# names the guide's step that explains the part below it. See
# docs/guides/vpn-tunnel.md.
#
#   (host) eth0 ── LAN 192.168.1.0/24, NAS 192.168.1.10
#   (host) ve-wg 192.168.15.5 ── ve-wg 192.168.15.1 [wg] wg0 ── VPN provider
#
# Needs nixosModules.netns-extras. Replace the WireGuard address, key and
# peer with your VPN provider's, and eth0 with the host's LAN interface.
{
  # (1) the tunnel
  networking.wireguard.interfaces.wg0 = {
    interfaceNamespace = "wg";
    ips = [ "10.64.1.2/32" ];
    privateKeyFile = "/secrets/wg0.key";
    peers = [
      {
        publicKey = "…";
        endpoint = "1.2.3.4:51820";
        allowedIPs = [
          "0.0.0.0/0"
          "::/0"
        ];
      }
    ];
  };

  networking.veths.wg = {
    _host = {
      # (3) the host's end of the veth
      addresses = [ "192.168.15.5/24" ];
      # (6) the NAS sees the host's address
      masquerade = true;
    };
    wg = {
      # (3) the namespace's end of the veth
      addresses = [ "192.168.15.1/24" ];
      # (3) replies to LAN clients, and (6) connections to the NAS
      routes = [ "192.168.1.0/24" ];
    };
  };

  # (3) the host's LAN interface, which port forwards take traffic from
  networking.nat.externalInterface = "eth0";

  networking.namespaces.wg = {
    config = {
      # (1) the VPN provider's nameserver
      networking.nameservers = [ "10.64.0.1" ];
      # (4) the peer port, open on the tunnel
      networking.firewall.interfaces.wg0 = {
        allowedTCPPorts = [ 60729 ];
        allowedUDPPorts = [ 60729 ];
      };
    };
    # (3) host port 9091 to the web interface, keeping client addresses
    portForwards = [
      {
        port = 9091;
        masquerade = false;
      }
    ];
    killSwitch = {
      # (5) new connections leave only through the tunnel
      interfaces = [ "wg0" ];
      # (6) except to the NAS
      allowedEgress = [ "192.168.1.10/32" ];
    };
  };

  # (2) Transmission, in the namespace
  services.transmission = {
    enable = true;
    settings = {
      # (3) the web interface on the namespace's end of the veth, where the
      # port forward and the host reach it, instead of 127.0.0.1
      rpc-bind-address = "192.168.15.1";
      # (3) the host, and LAN clients by their own addresses
      rpc-whitelist = "192.168.15.5,192.168.1.*";
      # (4) the port the VPN provider forwards
      peer-port = 60729;
    };
  };
  systemd.services.transmission.networkNamespace = "wg";
}
