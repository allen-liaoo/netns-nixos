# Builds one VM test (a file listed in a tests/<module>/vm/default.nix) with the
# checks every VM test gets appended to its script: see no-ordering-cycles.py.
# Not a test itself.
{
  pkgs,
  module,
}:
file:
let
  test = import file { inherit pkgs module; };
in
test.extend {
  modules = [
    {
      testScript = pkgs.lib.mkForce (test.config.testScriptString + builtins.readFile ./no-ordering-cycles.py);
    }
  ];
}
