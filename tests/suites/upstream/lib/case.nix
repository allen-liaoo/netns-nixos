# What cases.nix is written with (`h`), and how its entries are matched to
# the case ids the catalog scan finds (`resolve`). Plain data: nothing here
# evaluates a test, so ../../../catalog reads it too.
{ lib }:
let
  inherit (import ../adjustments.nix { inherit lib; }) adjustments;

  entry =
    e:
    {
      _type = "upstreamCase";
      adjust = [ ];
    }
    // e;
in
{
  h = {
    # The adjustments (../adjustments.nix), by name.
    adjust = adjustments;

    # The module's messages about configuration that can't work in a
    # namespace, and inNamespace, which prefixes one as the host gets it
    # (../../../../modules/netns/lib/limitations.nix): what h.rejected's
    # assertions, h.unsupported's warnings and ignoreWarnings' warnings are
    # written with.
    inherit (import ../../../../modules/netns/lib/limitations.nix { inherit lib; })
      messages
      inNamespace
      ;

    # Expected to work: the test passes. With `ignoreWarnings`, the
    # expectation is "works-anyway": the module gives warnings, but about
    # configuration the test doesn't check. As { checks; warnings; why; }:
    #   checks: what the test checks, which works in a namespace.
    #   warnings: the start of each warning that doesn't affect that. Any
    #     other warning still fails evaluation, and so does a listed one the
    #     case no longer gets, so the list is kept up to date.
    #   why: why those warnings don't affect what the test checks.
    # The warnings stay for users: anyone with the same configuration gets
    # them, and the same broken part.
    works =
      {
        adjust ? [ ],
        ignoreWarnings ? null,
      }:
      entry {
        expectation = if ignoreWarnings == null then "works" else "works-anyway";
        inherit adjust ignoreWarnings;
      };

    # Expected not to work, because the module (or the harness's limits)
    # reports the configuration unsupported: the test fails.
    #   warnings: every message the case is reported unsupported with,
    #     exactly: the module's warnings, and the harness's limits.
    #     Evaluation fails if it gets any other, or no longer gets a listed
    #     one.
    unsupported =
      {
        adjust ? [ ],
        warnings,
      }:
      assert lib.assertMsg (warnings != [ ]) "h.unsupported needs the warnings the case gets.";
      entry {
        expectation = "unsupported";
        inherit adjust warnings;
      };

    # Expected not to work, because the module refuses the configuration with
    # an assertion: the test can't be evaluated, so it isn't run.
    #   assertions: the message of every assertion the case fails, exactly.
    #     Evaluation fails if the case fails any other, or no longer fails
    #     a listed one.
    rejected =
      {
        adjust ? [ ],
        assertions,
      }:
      assert lib.assertMsg (assertions != [ ]) "h.rejected needs the assertions the case fails.";
      entry {
        expectation = "rejected";
        inherit adjust assertions;
      };

    # Expected not to work, for a reason the module can't see in the
    # configuration, usually something the test script does: the test fails.
    #   checks: what the test checks.
    #   reason: why that can't work in a namespace. Shown to users like the
    #     module's warnings, so it says what doesn't work, not what the test
    #     does.
    #   warnings: every message the case is reported unsupported with,
    #     exactly, if any (as h.unsupported's). Evaluation fails if it gets
    #     any other, or no longer gets a listed one.
    # Keep these rare: if the configuration can show the problem, a warning
    # in the module is better, because users get it too. Review them on
    # every nixpkgs bump.
    knownIssue =
      {
        adjust ? [ ],
        checks,
        reason,
        warnings ? [ ],
      }:
      entry {
        expectation = "known-issue";
        inherit
          adjust
          checks
          reason
          warnings
          ;
      };

    # Not worked through yet (the fix ladder in ../../../../docs/internals.md),
    # so not run: it may fail without a reason. Covers every case below the
    # attribute it's on.
    untriaged = entry { expectation = "untriaged"; };
  };

  # cases.nix's entries for `ids`, by id: the entry at the id's attribute
  # path, or an untriaged one above it. Fails evaluation unless every id has
  # one, and every entry is used.
  resolve =
    ids: cases:
    let
      flatten =
        path: v:
        if (v._type or null) == "upstreamCase" then
          { ${lib.concatStringsSep "." path} = v; }
        else if builtins.isAttrs v then
          lib.concatMapAttrs (n: flatten (path ++ [ n ])) v
        else
          throw "cases.nix: ${lib.concatStringsSep "." path} is neither a case nor a set of them";
      entries = flatten [ ] cases;

      # The entry at the id or, for an untriaged one, at its longest prefix.
      find =
        id:
        let
          path = lib.splitString "." id;
          prefixes = map (n: lib.concatStringsSep "." (lib.take n path)) (
            lib.reverseList (lib.range 1 (lib.length path))
          );
          at = lib.findFirst (p: entries ? ${p}) null prefixes;
        in
        if at == null || (at != id && entries.${at}.expectation != "untriaged") then null else at;
      found = lib.genAttrs ids find;

      missing = lib.filter (id: found.${id} == null) ids;
      used = lib.unique (lib.attrValues found);
      unused = lib.filter (p: !lib.elem p used) (lib.attrNames entries);
    in
    lib.throwIf (unused != [ ])
      "cases.nix has entries that match no case: ${lib.concatStringsSep ", " unused}. Only h.untriaged can cover the cases below it; any other entry is one case's."
      (
        lib.throwIf (missing != [ ])
          "cases.nix has no entry for these cases: ${lib.concatStringsSep ", " missing}. Add each, h.untriaged if it isn't worked through yet."
          (lib.mapAttrs (_: p: entries.${p}) found)
      );
}
