# input: slurped list of scan outputs ({ test: result })
(add) as $all
| ($all | to_entries) as $e
| def scans: [ (.nodes, .containers | .[]? | .[]), (.defaults, .nodeDefaults, .containerDefaults | .[]?) ];
{
  tests: ($e | length),
  failed: [ $e[] | select(.value.failed) | .key ],
  withStubErrors: [ $e[] | select(.value.failed | not) | select([.value | scans[] | .errors[]?] | length > 0) | .key ] | length,
  noNodeOptions: [ $e[] | select(.value.failed | not) | select([.value | scans[] | .options[]] | length == 0) | .key ] | length,
  stubErrorPaths: ([ $e[] | select(.value.failed | not) | .value | scans[] | .errors[] ] | group_by(.) | map({p: .[0], n: length}) | sort_by(-.n) | .[:25]),
  byOption: ([ $e[] | select(.value.failed | not) | .key as $t | .value | scans[] | .options[] | {o: ., t: $t} ]
             | group_by(.o) | map({key: .[0].o, value: (map(.t) | unique)}) | from_entries)
}
| .options = (.byOption | length)
