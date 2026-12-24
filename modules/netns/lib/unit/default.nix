# One namespace's units: what the names its harvested units use mean, what
# they're called on the host, and how those units are rebuilt there. Opened
# in two steps, the second for one namespace:
#   unitsLib = import ./lib/unit { inherit lib; };
#   units = unitsLib { hostConfig = config; nsName = n; };
# What doesn't depend on a namespace's configuration is in ../systemd.nix
# and ../namespaces.nix.
{ lib }:
{
  hostConfig,
  nsName,
}:
let
  open = file: import file { inherit lib; } { inherit hostConfig nsName; };
  parts = [
    (open ./names.nix)
    (open ./directives.nix)
    (open ./checks.nix)
    (open ./rebuilding.nix)
  ];
  # A name defined in two files would silently be taken from the later one.
  allNames = lib.concatMap lib.attrNames parts;
  duplicates = lib.unique (lib.filter (name: lib.count (n: n == name) allNames > 1) allNames);
in
if duplicates != [ ] then
  throw "lib/unit: defined in more than one file: ${toString duplicates}"
else
  lib.foldl' (merged: part: merged // part) { } parts
