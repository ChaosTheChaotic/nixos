rec {
  # Relative to the users runtime dir
  socketRelPath = "mpd/socket";

  # Ignored by clients when MPD_HOST is a socket path, but blissify warns if
  # MPD_PORT is missing, so we always provide it
  port = "6600";

  # Same path in systemd-specifier form (%t = runtime dir), for unit files and
  # for substituting @SOCKET@ in mpd.conf from mpd.nix
  systemdSocket = "%t/${socketRelPath}";

  shellEnv = ''
    MPD_SOCKET="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/${socketRelPath}"
    export MPD_SOCKET
    export MPD_HOST="''${MPD_HOST:-$MPD_SOCKET}"
    export MPD_PORT="''${MPD_PORT:-${port}}"
  '';
}
