{
  lib,
  enable ? false,
  cacheDir ? "/var/cache/ccache",
  # Applies to the compressed size on disk
  maxSize ? "10G",
  # zstd level. Higher = smaller cache, slightly slower stores
  # Reads (cache hits) decompress at the same speed at every level
  compressionLevel ? 5,

  sccacheEnable ? enable,
  sccacheRoot ? "/var/cache/sccache",
  # This is a soft cap: every sandboxed build runs its own sccache server and each
  # server only counts its own writes, so parallel builds can overshoot.
  # modules/ccache.nix adds a timer that wipes the cache at 1.5x this value
  sccacheMaxGiB ? 10,

  # Off by default: Zig has no size cap or eviction of its own and the hook your Zig packages use
  # may override the env vars below
  zigEnable ? false,
  zigRoot ? "/var/cache/zig",
  # Enforced only by the guard timer in modules/ccache.nix (wipes everything above this)
  zigMaxGiB ? 5,
}:

let
  # Written to ${cacheDir}/ccache.conf
  # Deliberately not part of the wrappers extraConfig below as changing a value here never changes a derivation hash
  # Tuning the cache cant trigger a rebuild
  confText =
    lib.concatStringsSep "\n" [
      "max_size = ${maxSize}"
      "umask = 007"
      "compression = true"
      "compression_level = ${toString compressionLevel}"
      # nixpkgs cc-wrapper injects -frandom-seed=<derivation hash>. Unless ccache
      # ignores it, every derivation change is a guaranteed cache miss
      "sloppiness = random_seed"
      "compiler_check = content"
    ]
    + "\n";

  # Shared by the stdenv wrapper (runs before every compile) and withCmakeLauncher (runs once at configure time)
  envSetup = ''
    export CCACHE_DIR=${lib.escapeShellArg cacheDir}
    if [ ! -w "$CCACHE_DIR" ]; then
      echo "ccache: $CCACHE_DIR is missing or not writable inside this build." >&2
      echo "ccache: check nix.settings.extra-sandbox-paths and that the running nix-daemon has picked it up." >&2
      echo "ccache: falling back to uncached compilation for this build." >&2
      export CCACHE_DISABLE=1
    fi
  '';

  overlay = _final: prev: {
    ccacheWrapper = prev.ccacheWrapper.override { extraConfig = envSetup; };
    # Marker so wrapStdenv can refuse a nixpkgs instance that never got this overlay
    ccacheOverlayApplied = true;
  };

  # Wrap any stdenv so its compiler goes through ccache
  # pkgs must be a nixpkgs instance that has overlay applied
  wrapStdenv =
    pkgs: base:
    if enable then
      assert lib.assertMsg (pkgs.ccacheOverlayApplied or false)
        "ccache: this nixpkgs instance was imported without ccache.overlay; builds would silently bypass the cache";
      pkgs.overrideCC base (pkgs.ccacheWrapper.override { cc = base.cc; })
    else
      base;

  stdenvFor = pkgs: wrapStdenv pkgs pkgs.stdenv;

  # For cmake pkgs which have stdenvs which cant be changed
  # Just tell cmake to run through ccache instead
  # Doesent touch the toolchain or the packages nixpkgs
  # Ccache sits outside the wrapper so flags the warpper injects arent part of the hash (contents of headers still are)
  withCmakeLauncher =
    pkgs: pkg:
    if enable then
      pkg.overrideAttrs (old: {
        nativeBuildInputs = (old.nativeBuildInputs or [ ]) ++ [ pkgs.ccache ];
        cmakeFlags = (old.cmakeFlags or [ ]) ++ [
          "-DCMAKE_C_COMPILER_LAUNCHER=ccache"
          "-DCMAKE_CXX_COMPILER_LAUNCHER=ccache"
        ];
        preConfigure = envSetup + (old.preConfigure or "");
      })
    else
      pkg;

  gib = n: n * 1073741824;

  # Cache lives in a subdirectory so the guard timer can wipe it without deleting config.toml
  sccacheData = "${sccacheRoot}/data";
  sccacheConfPath = "${sccacheRoot}/config.toml";

  # Same idea as confText: written to disk by the activation script, never part of a derivation hash,
  # so changing the cap does not rebuild any Rust package
  sccacheConfText = ''
    [cache.disk]
    dir = "${sccacheData}"
    size = ${toString (gib sccacheMaxGiB)}
  '';

  sccacheEnvSh = ''
    export SCCACHE_CONF=${lib.escapeShellArg sccacheConfPath}
    export SCCACHE_DIR=${lib.escapeShellArg sccacheData}
  '';

  # cargo runs: <this> <path-to-rustc> <args...>
  # Not named sccache/ccache on purpose: cc-rs special-cases wrappers by file name and would start
  # routing C compiles through it
  rustcCacheWrapper =
    pkgs:
    pkgs.writeShellScript "rustc-cache-wrapper" ''
      ${sccacheEnvSh}
      # Cache dir missing or not writable (daemon not restarted yet?): run rustc directly.
      # Silent, unlike the ccache fallback, because this runs once per crate
      if [ ! -w "$SCCACHE_DIR" ]; then
        exec "$@"
      fi
      # sccache has no umask setting. The server inherits this one, so entries stay
      # group-writable for the other nixbld uids that share the directory
      umask 007
      exec ${pkgs.sccache}/bin/sccache "$@"
    '';

  # Use for: any cargo-built package (buildRustPackage etc). Only rustc is cached here;
  # combine with withCcLauncher / ccache.stdenv for C code compiled by build scripts
  withSccache =
    pkgs: pkg:
    if sccacheEnable then
      pkg.overrideAttrs (old: {
        env = (old.env or { }) // {
          RUSTC_WRAPPER = "${rustcCacheWrapper pkgs}";
          # Incremental compilation is uncacheable by sccache and pointless in a from-scratch build
          CARGO_INCREMENTAL = "0";
        };
        # Prints hit/miss stats into nix log, and stops the per-build server cleanly
        postInstall = (old.postInstall or "") + ''
          (
            ${sccacheEnvSh}
            if [ -w "$SCCACHE_DIR" ]; then
              ${pkgs.sccache}/bin/sccache --show-stats || true
              ${pkgs.sccache}/bin/sccache --stop-server || true
            fi
          )
        '';
      })
    else
      pkg;

  # For packages whose stdenv cant be swapped (flake inputs etc) but whose build scripts compile
  # C/C++ through cc-rs / cmake-rs: prefix every CC*/CXX* variable with ccache.
  # cc-rs understands values like "ccache gcc"
  # If the package already uses ccache.stdenv do NOT also use this (double ccache)
  withCcLauncher =
    pkgs: pkg:
    if enable then
      pkg.overrideAttrs (old: {
        preBuild = ''
          ${envSetup}
          for v in $(compgen -e | grep -E '^((HOST|TARGET)_)?(CC|CXX)(_.*)?$'); do
            export "$v=${pkgs.ccache}/bin/ccache ''${!v}"
          done
        ''
        + (old.preBuild or "");
      })
    else
      pkg;

  # Zig caches by content hash natively; nothing wraps it. Inside the sandbox that cache dies with the
  # build, so point both cache dirs at a persistent bind-mounted path. Zig never evicts: see the guard timer
  withZigCache =
    pkg:
    if zigEnable then
      pkg.overrideAttrs (old: {
        preBuild = ''
          if [ -w ${lib.escapeShellArg "${zigRoot}/global"} ] && [ -w ${lib.escapeShellArg "${zigRoot}/local"} ]; then
            export ZIG_GLOBAL_CACHE_DIR=${lib.escapeShellArg "${zigRoot}/global"}
            export ZIG_LOCAL_CACHE_DIR=${lib.escapeShellArg "${zigRoot}/local"}
            umask 007
          fi
        ''
        + (old.preBuild or "");
      })
    else
      pkg;
in
{
  inherit
    enable
    cacheDir
    confText
    overlay
    wrapStdenv
    withCmakeLauncher
    # Rust
    sccacheEnable
    sccacheRoot
    sccacheData
    sccacheConfPath
    sccacheConfText
    sccacheMaxGiB
    withSccache
    withCcLauncher
    # Zig
    zigEnable
    zigRoot
    zigMaxGiB
    withZigCache
    ;

  # Default stdenv of pkgs ccache wrapped
  # Use for callPackge ./foo.nix { stdenv = ccache.stdenv pkgs; }
  stdenv = stdenvFor;

  # pkg.override { stdenv = <ccache-wrapped default stdenv of pkgs>; }.
  #   use for: packages whose function takes a plain stdenv argument.
  withCcache = pkgs: pkg: if enable then pkg.override { stdenv = stdenvFor pkgs; } else pkg;
}
