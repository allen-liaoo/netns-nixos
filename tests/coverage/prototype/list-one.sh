#!/usr/bin/env bash
# list-one.sh <nixpkgs> <outdir> <top-level-attr>
np=$1 out=$2 a=$3
if timeout 120 nix eval --impure --json --expr "import $(dirname "$0")/scan.nix { nixpkgs = \"$np\"; list = true; prefix = \"$a\"; }" > "$out/$a.json" 2> "$out/$a.err"; then
  rm -f "$out/$a.err"
else
  echo "$a" >> "$out/FAILED"
fi
