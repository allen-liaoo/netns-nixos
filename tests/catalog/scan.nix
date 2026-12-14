# Which options each test case sets, read from the case's own modules without
# evaluating NixOS: the walker below calls each module itself and walks the
# attribute set it returns against the options tree. Called by
# generate.sh, through default.nix; see docs/internals.md, "Coverage".
#
# Scopes (catalog.schema.json, `options`):
#   namespace  networking.* options in a namespace's configuration: an
#              upstream node's own definitions (its networking goes into a
#              namespace), or the value of this repo's deferredModule option
#              networking.namespaces.<name>.config;
#   module     options declared under this repo's modules/.
# Anything else (the host's own networking, services, ...) isn't recorded.
#
# Must be imported from a working tree, not the store: option declarations
# and files are recognised by this repo's path.
{
  system ? "x86_64-linux",
}:
let
  repo = toString ../..;
  lock = builtins.fromJSON (builtins.readFile ../../flake.lock);
  # The flake's nixpkgs pin, as the flake's checks and harness use it.
  nixpkgs = toString (builtins.fetchTree lock.nodes.${lock.nodes.${lock.root}.inputs.nixpkgs}.locked);
  pkgs = import nixpkgs {
    inherit system;
    config = { };
    overlays = [ ];
  };
  inherit (pkgs) lib;
  nixosDir = "${nixpkgs}/nixos";
  testsDir = "${nixosDir}/tests";

  suites = import ../suites.nix;
  # As strings: a path literal would be copied to the store, and the
  # declarations would no longer be under `repo`.
  suiteModule = s: toString s.module;

  # ---------------------------------------------------------------------------
  # Options: a test node's (NixOS plus the test VM's modules, which tests'
  # node modules read), with this repo's modules. A namespace's
  # configuration is a nested evaluation of NixOS's modules
  # (modules/netns/lib/nested.nix), so the same tree serves for its
  # networking.* options. Only declarations are evaluated.
  # ---------------------------------------------------------------------------
  options =
    (pkgs.testers.runNixOSTest {
      name = "coverage-scan";
      defaults.imports = map suiteModule (lib.attrValues suites);
      nodes.machine = { };
      testScript = "";
    }).config.node.type.getSubOptions
      [ ];

  # Only this repo declares it. Not options this repo merely extends with a
  # sub-option (systemd.services, containers).
  declaredHere =
    opt:
    let
      ds = opt.declarations or [ ];
    in
    ds != [ ] && lib.all (d: lib.hasPrefix "${repo}/modules/" (toString d)) ds;

  # The scope an option is recorded in, or null. `ns`: inside a namespace's
  # configuration.
  scopeOf =
    ns: opt:
    if declaredHere opt then
      (if ns then null else "module")
    else if ns && lib.head opt.loc == "networking" then
      "namespace"
    else
      null;

  # A namespace's configuration: this repo's deferredModule options.
  isNamespaceConfig = opt: declaredHere opt && (opt.type.name or "") == "deferredModule";

  # Every option in each scope that users see (visible, not internal), for
  # coverage.json: { <scope> = { <name> = { loc; declaredIn; }; }; }, with
  # declaredIn relative to its repo. A namespace's options are a plain NixOS
  # system's, as its nested evaluation sees them (modules/netns/lib/nested.nix).
  scopeOptions =
    let
      plain =
        (import "${nixosDir}/lib/eval-config.nix" {
          system = null;
          modules = [ { nixpkgs.pkgs = pkgs; } ];
        }).options;
      shown = opts: lib.filter (o: o.visible && !o.internal) (lib.optionAttrSetToDocList opts);
      relative =
        d:
        let
          r = relativeTo repo [ d ] ++ relativeTo nixpkgs [ d ];
        in
        if r != [ ] then lib.head r else throw "scan.nix: ${d} is in neither repo";
      index = os: lib.listToAttrs (map (o: lib.nameValuePair o.name {
        inherit (o) loc;
        declaredIn = map relative o.declarations;
      }) os);
    in
    {
      namespace = index (shown { inherit (plain) networking; });
      module = index (lib.filter declaredHere (shown options));
    };

  # ---------------------------------------------------------------------------
  # Module arguments. Real where they're lazy (lib, pkgs, modulesPath,
  # options, a test's node.specialArgs, a test node's config); throwing
  # stubs elsewhere (nodes, and config where there's no test node). Throws
  # are caught by tryEval, so a module whose structure reads a stub only
  # loses that subtree; most other errors (a missing attribute) abort the
  # evaluation.
  # ---------------------------------------------------------------------------
  stubConfig = lib.mapAttrsRecursiveCond (as: !lib.isOption as) (
    p: _: throw "stub: config.${lib.showOption p}"
  ) options;

  moduleArgs =
    specialArgs: config: name:
    specialArgs
    // {
      inherit
        lib
        pkgs
        name
        options
        config
        ;
      modulesPath = "${nixosDir}/modules";
      utils = import "${nixosDir}/lib/utils.nix" {
        inherit lib pkgs config;
      };
      nodes = throw "stub: nodes";
      containers = throw "stub: containers";
      specialArgs = { };
      _class = "nixos";
      _prefix = [ ];
      baseModules = throw "stub: baseModules";
      extraModules = [ ];
      modules = throw "stub: modules";
      noUserModules = throw "stub: noUserModules";
      extendModules = throw "stub: extendModules";
      moduleType = throw "stub: moduleType";
    };
  subArgs = name: {
    inherit lib pkgs name;
    config = throw "stub: submodule config";
    options = throw "stub: submodule options";
  };

  # Like lib.modules' applyModuleArgs: pass everything, lazily.
  callModule =
    args: f:
    f (
      args
      // lib.mapAttrs (n: _: args.${n} or (throw "stub: unknown module arg `${n}`")) (
        builtins.functionArgs f
      )
    );

  shorthandOnly = [
    "_class"
    "_file"
    "key"
    "disabledModules"
    "imports"
    "options"
    "config"
    "freeformType"
  ];

  # Imports that are recorded, not followed: NixOS's own modules and this
  # repo's. What a test sets is in its own files.
  isLibraryModule =
    i:
    (builtins.isPath i || builtins.isString i)
    && (
      lib.hasPrefix "${nixosDir}/modules/" (toString i) || lib.hasPrefix "${repo}/modules/" (toString i)
    );

  # A module -> [ { file; cfg; } ], following its imports except library
  # modules.
  collect =
    args: file: m0:
    let
      isFile = builtins.isPath m0 || builtins.isString m0;
      file' = if isFile then toString m0 else file;
      m1 = if isFile then import m0 else m0;
      m = if lib.isFunction m1 then callModule args m1 else m1;
      f = m._file or file';
      cfg = if m ? config || m ? options then m.config or { } else removeAttrs m shorthandOnly;
    in
    [
      {
        file = f;
        inherit cfg;
      }
    ]
    ++ lib.concatMap (collect args f) (lib.filter (i: !isLibraryModule i) (m.imports or [ ]));

  # ---------------------------------------------------------------------------
  # The walker: a raw config tree against an options tree, looking through
  # mkIf/mkMerge/mkOverride/mkOrder and into types with sub-options.
  # Returns hits: { <scope> = <option name>; }, { error = <path>; }, or
  # { file = <path>; } for files a namespace configuration imports.
  # ---------------------------------------------------------------------------
  safe =
    path: x:
    let
      r = builtins.tryEval (builtins.deepSeq x x);
    in
    if r.success then r.value else [ { error = lib.showOption path; } ];

  unwrap =
    f: v:
    let
      t = if lib.isAttrs v then v._type or null else null;
    in
    if t == "merge" then
      lib.concatMap (unwrap f) v.contents
    else if
      lib.elem t [
        "if"
        "override"
        "order"
      ]
    then
      unwrap f v.content
    else
      f v;

  # At an option, record it without forcing its value (a leaf may read
  # config). A value is forced only above options, where it must be an
  # attribute set of option names, or inside a type with sub-options.
  walk =
    ns: opts: path: v:
    if lib.isOption opts then
      let
        scope = scopeOf ns opts;
      in
      lib.optional (scope != null) { ${scope} = lib.showOption opts.loc; }
      ++ safe path (
        if !ns && isNamespaceConfig opts then
          unwrap (scanModule true (moduleArgs { } stubConfig "<namespace>") "<namespace config>") v
        else
          descend ns opts.type opts.loc path v
      )
    else
      unwrap (
        v:
        # Keys without a matching option (freeform settings, a helper's own
        # options) aren't forced.
        lib.optionals (lib.isAttrs v && !lib.isDerivation v && lib.isAttrs opts) (
          lib.concatLists (
            lib.mapAttrsToList (n: x: safe (path ++ [ n ]) (walk ns opts.${n} (path ++ [ n ]) x)) (
              lib.intersectAttrs opts v
            )
          )
        )
      ) v;

  # Only look inside a value whose type has sub-options; otherwise the value
  # is a leaf, and forcing it would evaluate whatever it reads.
  descend =
    ns: type: loc: path:
    if type.getSubOptions loc == { } || !walkable type then _: [ ] else descendInto ns type loc path;

  # Types the walker looks into. Not coercedTo: a value that's the
  # shorthand (networking.defaultGateway = "10.0.0.1") sets no sub-option,
  # and telling which it is means forcing it.
  walkable =
    type:
    isNixos type
    || lib.elem (type.name or "") [
      "submodule"
      "attrsOf"
      "lazyAttrsOf"
      "listOf"
    ]
    || (type.name or "") == "nullOr" && walkable type.nestedTypes.elemType;
  isNixos = type: (type.functor.payload.class or null) == "nixos";

  descendInto =
    ns: type: loc: path:
    unwrap (
      v:
      let
        n = type.name or "";
        elemType = type.nestedTypes.elemType or null;
        payload = type.functor.payload or { };
      in
      # A nested NixOS configuration (specialisation.<name>.configuration):
      # its options are recorded by their NixOS names.
      if isNixos type then
        scanModule ns (moduleArgs { } stubConfig (lib.last path)) "<nixos configuration>" v
      # An attribute set defines only config, which may include an option
      # named `config` (networking.namespaces.<name>.config).
      else if n == "submodule" && (payload.shorthandOnlyDefinesConfig or false) && lib.isAttrs v then
        walk ns (type.getSubOptions loc) path v
      else if n == "submodule" then
        lib.concatMap (m: walk ns (type.getSubOptions loc) path m.cfg) (
          collect (subArgs (lib.last path)) "<submodule>" v
        )
      else if
        lib.elem n [
          "attrsOf"
          "lazyAttrsOf"
        ]
        && lib.isAttrs v
      then
        lib.concatLists (
          lib.mapAttrsToList (
            k: x: safe (path ++ [ k ]) (descend ns elemType (loc ++ [ "<name>" ]) (path ++ [ k ]) x)
          ) v
        )
      else if n == "listOf" && lib.isList v then
        lib.concatMap (descend ns elemType (loc ++ [ "*" ]) (path ++ [ "*" ])) v
      else if n == "nullOr" && v != null then
        descend ns elemType loc path v
      else
        [ ]
    );

  # A module and the files it imports -> hits, including the files. In a
  # namespace only networking.* is recorded, so nothing else is walked:
  # walking forces values, and a value that fails in a way tryEval can't
  # catch aborts the whole scan.
  scanModule =
    ns: args: file: m:
    let
      mods = collect args file m;
      opts = if ns then { inherit (options) networking; } else options;
    in
    map (x: { inherit (x) file; }) mods ++ lib.concatMap (x: safe [ ] (walk ns opts [ ] x.cfg)) mods;

  # Hits -> { namespace; module; files; errors; }, files in the order met.
  summarise =
    hits:
    let
      pick = k: lib.unique (lib.concatMap (h: lib.optional (h ? ${k}) h.${k}) hits);
      sorted = k: lib.sort lib.lessThan (pick k);
    in
    {
      namespace = sorted "namespace";
      module = sorted "module";
      files = pick "file";
      errors = sorted "error";
    };

  # ---------------------------------------------------------------------------
  # A NixOS test's nodes, from its test-level definitions (the test
  # framework's own are left out). Every pkgs.nixosTests entry and every
  # runNixOSTest result exposes its test-level `options` and `config`.
  # ---------------------------------------------------------------------------
  isFramework = f: lib.hasPrefix "${nixosDir}/lib/testing/" f || lib.hasInfix "all-tests.nix#" f;
  userDefs = opt: lib.filter (d: !isFramework d.file) (opt.definitionsWithLocations or [ ]);

  # The file a node is written in. Legacy makeTest tests record their
  # definitions as "makeTest parameters", and generated ones as
  # <unknown-file>; the node attribute's own position still names the file.
  nodeFile =
    d: n:
    if lib.hasPrefix testsDir d.file || lib.hasPrefix repo d.file then
      d.file
    else
      (builtins.unsafeGetAttrPos n d.value).file or d.file;

  nodeFiles =
    t:
    lib.unique (
      lib.concatMap (d: lib.mapAttrsToList (n: _: nodeFile d n) d.value) (userDefs t.options.nodes)
    );

  # Every node definition, plus `defaults` and `nodeDefaults`, which apply to
  # every node. Not `containers`: test containers aren't nodes.
  scanTest =
    ns: t:
    let
      specialArgs =
        let
          r = builtins.tryEval (t.config.node.specialArgs or { });
        in
        if r.success then r.value else { };
      someNode = lib.head (lib.attrNames t.config.nodes);
      # The node's real configuration, for modules whose structure reads it
      # (router.nix: one interface per config.virtualisation.vlans). Lazy:
      # only what's read is evaluated, and leaf values aren't read.
      configOf = n: t.config.nodes.${n};
      nodes = lib.concatMap (
        d:
        lib.concatLists (
          lib.mapAttrsToList (
            n: m: scanModule ns (moduleArgs specialArgs (configOf n) n) (nodeFile d n) m
          ) d.value
        )
      ) (userDefs t.options.nodes);
      shared =
        lib.concatMap
          (
            o:
            map (d: scanModule ns (moduleArgs specialArgs (configOf someNode) someNode) d.file d.value) (
              userDefs t.options.${o}
            )
          )
          [
            "defaults"
            "nodeDefaults"
          ];
    in
    summarise (nodes ++ lib.concatLists shared);

  # Paths relative to `root`; others (the store, <unknown-file>) are dropped.
  relativeTo = root: fs: map (lib.removePrefix "${root}/") (lib.filter (lib.hasPrefix "${root}/") fs);

  # ---------------------------------------------------------------------------
  # Upstream: the tests below one top-level pkgs.nixosTests attribute, as
  # the harness takes them (tests/upstream/default.nix): a derivation is a
  # test, any other attribute set is recursed into.
  # ---------------------------------------------------------------------------
  testsAt =
    path: v:
    let
      r = builtins.tryEval (
        if lib.isDerivation v then
          lib.optional (v ? options.nodes) {
            inherit path;
            test = v;
          }
        else if lib.isAttrs v then
          lib.concatLists (lib.mapAttrsToList (n: testsAt (path ++ [ n ])) v)
        else
          [ ]
      );
    in
    if r.success then r.value else [ ];

  # Only the linux-latest kernel variant of tests run per kernel
  # (wireguard-basic-linux-latest, not wireguard-basic-linux-6_18).
  otherKernel = path: builtins.match ".*-linux-[0-9][0-9_]*" (lib.last path) != null;

  # files.nix entries are relative to nixos/tests; a trailing "/" means every
  # file below it.
  matches = entry: rel: if lib.hasSuffix "/" entry then lib.hasPrefix entry rel else rel == entry;

  # The cases below top-level attribute `top` whose nodes are written in a
  # files.nix file: { <id> = { files; namespace; module; errors; } }, or
  # { <id> = { failed = <files>; } } when the scan throws.
  upstream =
    top:
    let
      entries = import ../upstream/files.nix;
      cases = lib.filter (c: !otherKernel c.path) (testsAt [ top ] pkgs.nixosTests.${top});
      listed =
        c:
        let
          r = builtins.tryEval (
            lib.filter (f: lib.any (e: matches e (lib.removePrefix "${testsDir}/" f)) entries) (
              nodeFiles c.test
            )
          );
        in
        if r.success then r.value else [ ];
      scan =
        c: defining:
        let
          s = scanTest true c.test;
          r = builtins.tryEval (builtins.deepSeq s s);
          rel = relativeTo nixpkgs;
        in
        if r.success then
          r.value
          // {
            # The files.nix files first: the case is defined there.
            files = rel (lib.unique (lib.sort lib.lessThan defining ++ r.value.files));
          }
        else
          { failed = rel defining; };
    in
    lib.listToAttrs (
      lib.concatMap (
        c:
        let
          defining = listed c;
        in
        lib.optional (defining != [ ]) (
          lib.nameValuePair (lib.concatStringsSep "." c.path) (scan c defining)
        )
      ) cases
    );

  # ---------------------------------------------------------------------------
  # This repo's checks, from each suite's default.nix, with tests/lib/eval.nix
  # and the `vm` builder replaced by markers: nothing is built or evaluated
  # beyond the VM tests' test-level evaluation.
  # ---------------------------------------------------------------------------
  evalLib = "${repo}/tests/lib/eval.nix";
  localImport =
    p:
    let
      s = toString p;
      file = if lib.pathIsDirectory p then "${s}/default.nix" else s;
    in
    if file == evalLib then
      _: spec: { __eval = spec; }
    else if lib.hasPrefix "${repo}/tests/" file then
      scopedImport { import = localImport; } file
    else
      import p;

  localChecks = lib.concatMapAttrs (
    prefix: s:
    let
      module = suiteModule s;
      checks = localImport (toString s.dir) {
        nixpkgs = {
          inherit lib;
          legacyPackages.${system} = pkgs;
        };
        inherit system module;
        vm = file: { __vm = file; };
      };
    in
    lib.mapAttrs' (n: c: lib.nameValuePair "${prefix}-${n}" (c // { inherit module; })) checks
  ) suites;

  scanLocal =
    c:
    let
      rel = relativeTo repo;
    in
    if c ? __vm then
      let
        s = scanTest false (
          import c.__vm {
            inherit pkgs;
            inherit (c) module;
          }
        );
      in
      {
        type = "vm";
        inherit (s) namespace module errors;
        files = rel (lib.unique ([ (toString c.__vm) ] ++ s.files));
      }
    else
      let
        pieces = c.__eval.pieces;
        piece =
          p:
          (import p {
            inherit lib;
            h = throw "stub: h";
          }).module or { };
        # Only `module`: a piece's badModule is configuration expected to be
        # rejected, which doesn't show that any option works.
        s = summarise (
          lib.concatMap (p: scanModule false (moduleArgs { } stubConfig "eval") (toString p) (piece p)) pieces
        );
      in
      {
        type = "eval";
        inherit (s) namespace module errors;
        files = rel (
          lib.unique (
            [ (builtins.unsafeGetAttrPos "pieces" c.__eval).file ] ++ map toString pieces ++ s.files
          )
        );
      };
in
{
  inherit
    lib
    nixpkgs
    upstream
    matches
    scopeOptions
    ;
  # Top-level pkgs.nixosTests attributes, for one process each.
  upstreamTops = lib.attrNames pkgs.nixosTests;
  local = lib.mapAttrs (_: scanLocal) localChecks;
}
