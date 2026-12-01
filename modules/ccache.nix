{
  config,
  lib,
  pkgs,
  ccache,
  ...
}:

let
  cfg = config.programs.ccache;
  dir = toString cfg.cacheDir;
  install = "${pkgs.coreutils}/bin/install";
  anyGuarded = ccache.sccacheEnable || ccache.zigEnable;

  gib = n: n * 1073741824;
  # sccaches cap is per server process and every sandboxed build runs its own, so the real size can
  # exceed it. Hard stop at 1.5x
  sccacheHardLimit = gib ccache.sccacheMaxGiB * 3 / 2;
  zigHardLimit = gib ccache.zigMaxGiB;

  guardScript = ''
    # guard <dir to measure> <limit in bytes> <dirs whose contents get wiped>...
    guard() {
      measure=$1 limit=$2
      shift 2
      size=$(${pkgs.coreutils}/bin/du -sb "$measure" | ${pkgs.coreutils}/bin/cut -f1)
      if [ "$size" -gt "$limit" ]; then
        echo "cache-guard: $measure is $size bytes (limit $limit), wiping"
        for d in "$@"; do
          ${pkgs.findutils}/bin/find "$d" -mindepth 1 -delete
        done
      fi
    }
  ''
  + lib.optionalString ccache.sccacheEnable ''
    guard ${ccache.sccacheData} ${toString sccacheHardLimit} ${ccache.sccacheData}
  ''
  + lib.optionalString ccache.zigEnable ''
    guard ${ccache.zigRoot} ${toString zigHardLimit} ${ccache.zigRoot}/global ${ccache.zigRoot}/local
  '';
in
{
  programs.ccache = {
    enable = true;
    cacheDir = ccache.cacheDir;

    # Keep packageNames empty as it only handles top level stuff and it rewrites every name listed
    # Naming a package that is binary cached in remote would make it into a local build
    # Nixpkgs only configures ccache wrapper when list is nonempty so we configure it outselves via ccache.overlay
  };

  environment.systemPackages = [
    pkgs.ccache
  ]
  ++ lib.optional ccache.sccacheEnable pkgs.sccache;

  nix.settings.extra-sandbox-paths = [
    dir
  ]
  ++ lib.optional ccache.sccacheEnable ccache.sccacheRoot
  ++ lib.optional ccache.zigEnable ccache.zigRoot;

  nixpkgs.overlays = [ ccache.overlay ];

  # Kept as a real file (not a store symlink) because the sandbox only sees ${dir}, not arbitrary store paths.
  # The 2775 (setgid) on the sccache/zig dirs makes new files inherit the build group so builds running as
  # different uids can all write; neither tool has a umask setting of its own (the wrappers set one)
  system.activationScripts.ccacheConf = ''
    ${install} -d -m 0775 -o ${cfg.owner} -g ${cfg.group} ${dir}
    ${install} -D -m 0664 -o ${cfg.owner} -g ${cfg.group} \
      ${pkgs.writeText "ccache.conf" ccache.confText} ${dir}/ccache.conf
  ''
  + lib.optionalString ccache.sccacheEnable ''
    ${install} -d -m 2775 -o ${cfg.owner} -g ${cfg.group} ${ccache.sccacheRoot} ${ccache.sccacheData}
    ${install} -D -m 0664 -o ${cfg.owner} -g ${cfg.group} \
      ${pkgs.writeText "sccache-config.toml" ccache.sccacheConfText} ${ccache.sccacheConfPath}
  ''
  + lib.optionalString ccache.zigEnable ''
    ${install} -d -m 2775 -o ${cfg.owner} -g ${cfg.group} \
      ${ccache.zigRoot} ${ccache.zigRoot}/global ${ccache.zigRoot}/local
  '';

  # Backstop for the two caches that cant enforce their own cap (see lib/ccache.nix).
  # Blunt on purpose: wiping everything is always safe, a cold cache only costs time.
  # A build running at the exact moment of a wipe can fail once; rerunning it is fine
  systemd.services.cache-size-guard = lib.mkIf anyGuarded {
    description = "Wipe sccache/zig caches that exceeded their hard size limit";
    serviceConfig.Type = "oneshot";
    script = guardScript;
  };
  systemd.timers.cache-size-guard = lib.mkIf anyGuarded {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
    };
  };
}
