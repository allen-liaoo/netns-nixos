# The test suites, each split into sets of cases, for the runner
# (scripts/run-set.sh) and CI: `<suite>.<set>` is a list of cases.
#
#   suite         set                              cases
#   netns         eval, vm                         this repo's checks
#   netns-extras  eval, vm                         (suites/<suite>)
#   examples      vm
#   upstream      the test file, e.g. nat, or      the triaged upstream cases
#                 a shard of one: networking/      (suites/upstream)
#                 networkd-and-scripted/1, ...
#
# CI runs a set per job, so an upstream test file whose cases would take
# longer than `secondsPerShard` is split into shards that take about as long
# as each other (`shardSet`).
#
# Case ids are the coverage data's (catalog.json). This repo's cases
# come from the flake's checks; upstream's from the catalog, which also says
# which test file each is in. Each case is
# { id, type, installable, expectation, check?, catalog }: `installable` is
# what to build, relative to the flake; `expectation` is cases.nix's (works
# for this repo's). An upstream case's `check` is what to evaluate for its
# reasons not to work, which checks its expectation (suites/upstream). It
# isn't evaluated here: an upstream case's evaluation takes gigabytes, and
# the runner evaluates one case at a time. `catalog` is what catalog.json
# records for the case ({ expectation; reasons; }), which the runner compares
# with what it evaluates; if they differ, catalog.json needs regenerating
# (nix run .#generate-catalog).
{
  lib,
  system,
  checks,
  upstreamTests,
}:
let
  catalog = (lib.importJSON ./catalog.json).cases;

  # A check's suite is the longest prefix of its name among the suites of
  # checks (suites/default.nix), so netns-extras-eval is netns-extras', not
  # netns'.
  prefixes = lib.sort (a: b: lib.stringLength a > lib.stringLength b) (
    lib.attrNames (lib.filterAttrs (_: s: s.checks or true) (import ./suites))
  );
  suiteOfCheck =
    check:
    lib.findFirst (p: lib.hasPrefix "${p}-" check) (throw "sets.nix: ${check} matches no suite") prefixes;

  # What catalog.json records for case `id`.
  recorded = id: {
    expectation = catalog.${id}.expectation or null;
    reasons = catalog.${id}.reasons or [ ];
  };

  # A suite's evaluation check is <prefix>-eval; the rest are VM tests (see
  # netns/default.nix).
  local =
    check:
    let
      suite = suiteOfCheck check;
      type = if check == "${suite}-eval" then "eval" else "vm";
    in
    {
      inherit suite;
      set = type;
      case = {
        id = "${type}/${check}";
        inherit type;
        installable = "checks.${system}.${check}";
        expectation = "works";
        catalog = recorded "${type}/${check}";
      };
    };

  upstream =
    id: c:
    let
      t = upstreamTests.triaged.${c.upstreamAttr};
      attr = "legacyPackages.${system}.upstreamTests.triaged.\"${c.upstreamAttr}\"";
    in
    {
      suite = "upstream";
      set = lib.removeSuffix ".nix" (lib.removePrefix "nixos/tests/" (lib.head c.files));
      case = {
        inherit id;
        inherit (c) type;
        inherit (t) expectation;
        installable = "${attr}.test";
        check = "${attr}.reasons";
        catalog = recorded id;
      };
    };

  # About how many seconds an upstream case takes, by its expectation. A
  # rejected case is only evaluated (scripts/run-set.sh); a case expected not
  # to work often runs until its 300 s timeout (suites/upstream).
  secondsOf =
    case:
    {
      rejected = 10;
      works = 60;
      works-anyway = 60;
    }
    .${case.expectation} or 300;
  # The most seconds of cases one set takes before it's split into shards:
  # about 7.5 minutes of cases, 2 at a time.
  secondsPerShard = 900;

  # A set as the sets CI runs, from its name and its cases: { <name> = cases; }
  # if they fit in secondsPerShard, or else { "<name>/1" = …; "<name>/2" = …; }
  # with as many shards as they need. Each case, the most costly first, goes to
  # the shard with the fewest seconds so far, so the slowest cases are spread
  # out, and each shard runs its slowest first.
  shardSet =
    setName: cases:
    let
      totalSeconds = lib.foldl' (sum: case: sum + secondsOf case) 0 cases;
      shardCount = (totalSeconds + secondsPerShard - 1) / secondsPerShard;
      isCostlier =
        a: b: if secondsOf a != secondsOf b then secondsOf a > secondsOf b else a.id < b.id;
      casesByCost = lib.sort isCostlier cases;
      emptyShards = lib.genList (_: {
        seconds = 0;
        cases = [ ];
      }) shardCount;
      # The position of the first shard with the fewest seconds.
      leastLoadedIndex =
        shards:
        let
          shardSeconds = map (shard: shard.seconds) shards;
          fewestSeconds = lib.foldl' lib.min (lib.head shardSeconds) shardSeconds;
        in
        lib.lists.findFirstIndex (shard: shard.seconds == fewestSeconds) 0 shards;
      # The shards, with `case` added to the one with the fewest seconds.
      addToLeastLoaded =
        shards: case:
        let
          target = leastLoadedIndex shards;
          addCase = shard: {
            seconds = shard.seconds + secondsOf case;
            cases = shard.cases ++ [ case ];
          };
        in
        lib.imap0 (index: shard: if index == target then addCase shard else shard) shards;
      filledShards = lib.foldl' addToLeastLoaded emptyShards casesByCost;
      # Each shard's cases, by its name: the set's, then its number from 1.
      namedShard = index: shard: lib.nameValuePair "${setName}/${toString (index + 1)}" shard.cases;
      namedShards = lib.imap0 namedShard filledShards;
    in
    if shardCount <= 1 then { ${setName} = cases; } else lib.listToAttrs namedShards;

  entries =
    map local (lib.attrNames (removeAttrs checks [ "upstream" ]))
    # Untriaged upstream cases aren't run.
    ++ lib.mapAttrsToList upstream (
      lib.filterAttrs (_: c: c.type == "upstream" && upstreamTests.triaged ? ${c.upstreamAttr}) catalog
    );
in
lib.mapAttrs (
  suite: inSuite:
  let
    # The suite's entries, by set.
    entriesBySet = lib.groupBy (e: e.set) inSuite;
    # Each set's cases.
    casesBySet = lib.mapAttrs (_: map (e: e.case)) entriesBySet;
  in
  # Only upstream's cases have a cost estimate (secondsOf).
  if suite == "upstream" then lib.concatMapAttrs shardSet casesBySet else casesBySet
) (lib.groupBy (e: e.suite) entries)
