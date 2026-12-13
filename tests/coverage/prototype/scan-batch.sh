#!/usr/bin/env bash
# scan-batch.sh <nixpkgs> <outdir> <test>...   (falls back to one process per test)
np=$1 out=$2; shift 2
dir=$(dirname "$0")
run() { # <outfile> <tests...>
  local o=$1; shift
  local list; list=$(printf '"%s" ' "$@")
  timeout 300 nix eval --impure --json --expr "import $dir/scan.nix { nixpkgs = \"$np\"; tests = [ $list ]; }" > "$o" 2> "$o.err" && rm -f "$o.err"
}
id=$(printf '%s\n' "$@" | sha1sum | cut -c1-12)
if ! run "$out/b-$id.json" "$@"; then
  rm -f "$out/b-$id.json" "$out/b-$id.json.err"
  for t in "$@"; do run "$out/t-$t.json" "$t" || { rm -f "$out/t-$t.json"; echo "$t" >> "$out/FAILED"; }; done
fi
