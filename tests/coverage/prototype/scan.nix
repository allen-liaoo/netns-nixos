# PROTOTYPE (from the design conversation; see docs/plans/coverage.md).
# Which NixOS options does each upstream NixOS test set on its nodes,
# without evaluating the nodes' NixOS systems?
#
#   nix eval --impure --json --expr 'import ./scan.nix { nixpkgs = "<nixpkgs path>"; list = true; prefix = ""; }'   # top-level names
#   nix eval --impure --json --expr 'import ./scan.nix { nixpkgs = "<nixpkgs path>"; list = true; prefix = "nat"; }' # test attr paths
#   nix eval --impure --json --expr 'import ./scan.nix { nixpkgs = "<nixpkgs path>"; tests = [ "nat.firewall" ]; }'
#
# <nixpkgs path> must be a string (a path literal is copied to the store
# under another name, which breaks the path comparisons below).
{
  nixpkgs,
  system ? "x86_64-linux",
  list ? false,
  tests ? [ ],
  expose ? false, # internals, for other scripts
  prefix ? null, # list: only this top-level attr; "" lists top-level names
}:
let
  pkgs = import nixpkgs {
    inherit system;
    config = { };
    overlays = [ ];
  };
  inherit (pkgs) lib;
  nixosDir = "${toString nixpkgs}/nixos";
  testsDir = "${nixosDir}/tests";

  # ---------------------------------------------------------------------------
  # 1. Capture every test's test-level evaluation (cheap: it is the test
  #    framework's module system, not NixOS), by making evalTest return
  #    the evaluation instead of `.config.result` (the driver derivation).
  #    Both runTest and legacy make-test-python/makeTest go through
  #    nixos/lib/default.nix's evalTest, which testing-python.nix imports.
  # ---------------------------------------------------------------------------
  fakeNixosLib =
    a:
    let
      l = import "${nixosDir}/lib/default.nix" a;
    in
    l
    // {
      evalTest = m: {
        config = {
          test = { }; # makeTest does `testConfig.test // testConfig`
          result.__eval = l.evalTest m;
        };
      };
    };
  fakeTestingPython = scopedImport {
    import = p: if toString p == "${nixosDir}/lib/default.nix" then fakeNixosLib else import p;
  } "${nixosDir}/lib/testing-python.nix";

  # all-tests.nix and the legacy test files under nixos/tests import
  # testing-python.nix (directly or via make-test-python.nix).
  testsImport =
    p:
    let
      s = toString p;
      file = if lib.pathIsDirectory p then "${s}/default.nix" else s;
    in
    if s == "${nixosDir}/lib/testing-python.nix" then
      fakeTestingPython
    else if lib.hasPrefix testsDir s && lib.hasSuffix ".nix" file then
      scopedImport { import = testsImport; } file
    else
      import p;

  # all-tests.nix also callPackage's eval-only checks living next to modules
  # (nixos/modules/**/test.nix); they are not VM tests and evaluate on import.
  # Files under nixos/tests go through testsImport so their legacy imports
  # are intercepted too.
  wrapCallPackage =
    cp: fn: args:
    if lib.hasPrefix testsDir (toString fn) then
      cp (testsImport fn) args
    else
      { __notVmTest = toString fn; };
  testPkgs = pkgs // {
    callPackage = wrapCallPackage pkgs.callPackage;
    pkgsLinux = pkgs.pkgsLinux // {
      callPackage = wrapCallPackage pkgs.pkgsLinux.callPackage;
    };
  };

  allTests = scopedImport { import = testsImport; } "${testsDir}/all-tests.nix" {
    inherit system;
    pkgs = testPkgs;
    callTest = t: { __captured = t.result.__eval or t.__eval; };
  };

  # Attr paths of captured tests (leaves).
  enumerate =
    path: v:
    if v ? __captured then
      [ (lib.concatStringsSep "." path) ]
    else if lib.isAttrs v && !lib.isDerivation v then
      lib.concatLists (
        lib.mapAttrsToList (
          n: x:
          let
            r = builtins.tryEval (enumerate (path ++ [ n ]) x);
          in
          if r.success then r.value else [ ]
        ) (removeAttrs v [ "passthru" "recurseForDerivations" ])
      )
    else
      [ ];

  # ---------------------------------------------------------------------------
  # 2. Stub module arguments. Real where it is lazy and free (lib, pkgs,
  #    modulesPath, options); throwing stubs where real values need a
  #    NixOS evaluation (config, nodes). Throws are catchable by tryEval,
  #    so a module whose *structure* depends on config only loses that subtree.
  # ---------------------------------------------------------------------------
  # Node options as a test node sees them (module-list + qemu-vm + test base),
  # computed once from a trivial test. Only declarations are evaluated.
  baseOptions =
    (fakeTestingPython { inherit system pkgs; }).evalTest {
      name = "base";
      nodes.machine = { };
      testScript = "";
    };
  nodeOptions = baseOptions.config.result.__eval.config.node.type.getSubOptions [ ];

  stubConfig = lib.mapAttrsRecursiveCond (as: !lib.isOption as) (
    p: _: throw "stub: config.${lib.showOption p}"
  ) nodeOptions;

  nodeArgs = name: {
    inherit lib pkgs name;
    modulesPath = "${nixosDir}/modules";
    config = stubConfig;
    options = nodeOptions;
    utils = import "${nixosDir}/lib/utils.nix" {
      inherit lib pkgs;
      config = stubConfig;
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
      args // lib.mapAttrs (n: _: args.${n} or (throw "stub: unknown module arg `${n}`")) (builtins.functionArgs f)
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

  # A module -> [ { file; cfg; } ], following imports outside nixos/modules
  # (test helpers such as tests/common/*.nix). Imports of NixOS's own
  # modules are recorded, not followed.
  collect =
    args: file: m0:
    let
      isFile = builtins.isPath m0 || builtins.isString m0;
      file' = if isFile then toString m0 else file;
      m1 = if isFile then import m0 else m0;
      m = if lib.isFunction m1 then callModule args m1 else m1;
      f = m._file or file';
      cfg =
        if m ? config || m ? options then m.config or { } else removeAttrs m shorthandOnly;
      imps = m.imports or [ ];
      isNixosModule = i: (builtins.isPath i || builtins.isString i) && lib.hasPrefix "${nixosDir}/modules/" (toString i);
      own = lib.filter (i: !isNixosModule i) imps;
      nixosImports = map toString (lib.filter isNixosModule imps);
    in
    [
      {
        file = f;
        inherit cfg nixosImports;
      }
    ]
    ++ lib.concatMap (collect args f) own;

  # ---------------------------------------------------------------------------
  # 3. Walk a raw config tree against an options tree, looking through
  #    mkIf/mkMerge/mkOverride/mkOrder, descending into submodule types.
  #    Emits option paths in the manual's `<name>` notation.
  # ---------------------------------------------------------------------------
  safe =
    path: x:
    let
      r = builtins.tryEval (builtins.deepSeq x x);
    in
    if r.success then r.value else [ { error = lib.showOption path; } ];

  # At an option boundary, record it without forcing the value: a leaf value
  # may reference config. Only above options (where the value must be an
  # attrset of option names) or inside sub-option types is the value forced.
  walk =
    opts: path: v:
    if lib.isOption opts then
      [ { option = lib.showOption opts.loc; } ] ++ safe path (descendWrapped opts.type opts.loc path v)
    else
      let
        t = v._type or null;
      in
      if t == "merge" then
        lib.concatMap (walk opts path) v.contents
      else if
        lib.elem t [
          "if"
          "override"
          "order"
        ]
      then
        walk opts path v.content
      else if lib.isAttrs v && !lib.isDerivation v && lib.isAttrs opts then
        lib.concatLists (
          lib.mapAttrsToList (n: x: safe (path ++ [ n ]) (walk (opts.${n} or null) (path ++ [ n ]) x)) v
        )
      else
        [ { unknown = lib.showOption path; } ];

  descend =
    type: loc: path: v:
    let
      n = type.name or "";
      elemType = type.nestedTypes.elemType or null;
    in
    # Only look inside a value whose type has sub-options; otherwise the value
    # is a leaf and forcing it would evaluate whatever it references.
    if type.getSubOptions loc == { } then
      [ ]
    else if n == "submodule" then
      let
        sub = type.getSubOptions loc;
      in
      lib.concatMap (m: walk sub path m.cfg) (collect (subArgs (lib.last path)) "<submodule>" v)
    else if
      lib.elem n [
        "attrsOf"
        "lazyAttrsOf"
      ]
      && lib.isAttrs v
    then
      lib.concatLists (
        lib.mapAttrsToList (
          k: x: safe (path ++ [ k ]) (descendWrapped elemType (loc ++ [ "<name>" ]) (path ++ [ k ]) x)
        ) v
      )
    else if n == "listOf" && lib.isList v then
      lib.concatMap (descendWrapped elemType (loc ++ [ "*" ]) (path ++ [ "*" ])) v
    else if n == "nullOr" && v != null then
      descend elemType loc path v
    else
      [ ];

  descendWrapped =
    type: loc: path: v:
    if type.getSubOptions loc == { } then
      [ ]
    else
      let
        t = v._type or null;
      in
      if t == "merge" then
        lib.concatMap (descendWrapped type loc path) v.contents
      else if
        lib.elem t [
          "if"
          "override"
          "order"
        ]
      then
        descendWrapped type loc path v.content
      else
        descend type loc path v;

  # ---------------------------------------------------------------------------
  # 4. Per test: node modules from the test-level definitions of
  #    nodes / containers / defaults / nodeDefaults / containerDefaults.
  # ---------------------------------------------------------------------------
  isFramework = f: lib.hasPrefix "${nixosDir}/lib/testing/" f || lib.hasInfix "all-tests.nix#" f;

  userDefs =
    opt: lib.filter (d: !isFramework d.file) (opt.definitionsWithLocations or [ ]);

  # Module arguments and options tree a node's modules are scanned against:
  # shared base options and throwing config/nodes stubs (no NixOS eval).
  nodeCtx = e: kind: name: {
    args = nodeArgs name;
    opts = nodeOptions;
  };

  scanModule =
    ctx: file: m:
    let
      mods = collect ctx.args file m;
      hits = lib.concatMap (x: safe [ ] (walk ctx.opts [ ] x.cfg)) mods;
      pick = k: lib.unique (lib.concatMap (h: lib.optional (h ? ${k}) h.${k}) hits);
    in
    {
      options = pick "option";
      errors = pick "error";
      unknown = pick "unknown";
      imports = lib.unique (lib.concatMap (x: x.nixosImports) mods);
      files = lib.unique (map (x: x.file) mods);
    };

  # defaults apply to every node/container; scan them in the first one's context.
  scanDeferred =
    e: kind: opt:
    let
      names = lib.attrNames e.config.${kind};
    in
    lib.optionals (names != [ ]) (
      map (d: safe [ kind ] (scanModule (nodeCtx e kind (lib.head names)) d.file d.value)) (
        userDefs opt
      )
    );

  # The file a node is written in. Legacy makeTest tests record their
  # definitions as "makeTest parameters", and generated tests as
  # <unknown-file>; the node attribute's own position still names the file.
  nodeFile =
    d: n:
    if lib.hasPrefix testsDir d.file then d.file else (builtins.unsafeGetAttrPos n d.value).file or d.file;

  scanNodes =
    e: kind:
    lib.zipAttrsWith (_: vs: vs) (
      map (d: lib.mapAttrs (n: m: safe [ n ] (scanModule (nodeCtx e kind n) (nodeFile d n) m)) d.value) (
        userDefs e.options.${kind}
      )
    );

  scanTest =
    attrPath:
    let
      e = (lib.attrByPath (lib.splitString "." attrPath) null allTests).__captured;
      o = e.options;
    in
    {
      nodes = scanNodes e "nodes";
      containers = scanNodes e "containers";
      defaults = scanDeferred e "allMachines" o.defaults;
      nodeDefaults = scanDeferred e "nodes" o.nodeDefaults;
      containerDefaults = scanDeferred e "containers" o.containerDefaults;
    };
in
if expose then
  { inherit allTests lib; baseEval = baseOptions.config.result.__eval; }
else if list then
  if prefix == "" then builtins.attrNames allTests
  else if prefix != null then enumerate [ prefix ] allTests.${prefix}
  else enumerate [ ] allTests
else
  lib.genAttrs tests (
    t:
    let
      r = builtins.tryEval (builtins.deepSeq (scanTest t) (scanTest t));
    in
    if r.success then r.value else { failed = true; }
  )
