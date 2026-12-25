# The guide's scenario, written with the options in options.nix: a may open
# connections to b, c and the LAN, b to c, and c to no one. Import it with
# one of the implementations, router.nix or veth-pairs.nix.
{
  isolation = {
    lanSubnet = "192.168.1.0/24";
    namespaces = {
      a = {
        id = 1;
        ports = [ 80 ];
        talksTo = [
          "b"
          "c"
        ];
        lan = true;
      };
      b = {
        id = 2;
        ports = [ 80 ];
        talksTo = [ "c" ];
      };
      c = {
        id = 3;
        ports = [ 80 ];
      };
    };
  };
}
