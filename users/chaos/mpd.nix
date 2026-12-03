{
  pkgs,
  inputs,
  arch,
  ccache,
  ...
}:

let
  mpd-minimal = pkgs.callPackage ../../pkgs/mpd-minimal.nix {
    inherit arch;
    mpdSrc = inputs.mpd;
    stdenv = ccache.stdenv pkgs;
  };

  blissSync = pkgs.callPackage ../../pkgs/bliss-sync.nix { };

  mpdConfTemplate = pkgs.writeText "mpd.conf.in" ''
    music_directory     "~/Music"
    playlist_directory  "~/.local/share/mpd/playlists"
    db_file             "~/.local/share/mpd/database"
    state_file          "~/.local/share/mpd/state"

    # Unix socket only (the build has TCP disabled)
    bind_to_address     "@SOCKET@"

    auto_update         "yes"
    # Don't start blasting music at login just because it was playing last time
    restore_paused      "yes"

    audio_output {
      type "pipewire"
      name "PipeWire"
    }
  '';

  mpdStart = pkgs.writeShellApplication {
    name = "mpd-start";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnused
    ];
    text = ''
      # Set by systemd because of RuntimeDirectory=mpd (-> $XDG_RUNTIME_DIR/mpd)
      : "''${RUNTIME_DIRECTORY:?must be started by systemd}"

      socket="$RUNTIME_DIRECTORY/socket"
      conf="$RUNTIME_DIRECTORY/mpd.conf"

      mkdir -p "$HOME/.local/share/mpd/playlists"
      rm -f "$socket"
      sed "s|@SOCKET@|$socket|g" ${mpdConfTemplate} > "$conf"

      exec ${mpd-minimal}/bin/mpd --no-daemon "$conf"
    '';
  };
in
{
  home = {
    packages = [ pkgs.mpc ];

    # Lets mpc, ncmpcpp, etc. find the daemon without flags
    # (Values may reference other env vars; this is expanded when the shell sources it.)
    sessionVariables.MPD_HOST = "$XDG_RUNTIME_DIR/mpd/socket";
  };

  systemd.user.services = {
    mpd = {
      Unit = {
        Description = "Music Player Daemon";
        After = [ "pipewire.service" ];
      };
      Service = {
        Type = "simple";
        ExecStart = "${mpdStart}/bin/mpd-start";
        Restart = "on-failure";
        RestartSec = "2s";
        RuntimeDirectory = "mpd"; # $XDG_RUNTIME_DIR/mpd, holds socket + rendered config
        RuntimeDirectoryMode = "0700";
      };
      Install.WantedBy = [ "default.target" ];
    };

    # Exposes MPD on the session bus so quickshell / vicinae player-pilot /
    # playerctl -p mpd can see and control it.
    # TODO: Remove with migration off wayland
    mpd-mpris = {
      Unit = {
        Description = "MPRIS bridge for MPD";
        After = [ "mpd.service" ];
        Requires = [ "mpd.service" ];
        PartOf = [ "mpd.service" ];
      };
      Service = {
        # -no-instance -> stable bus name org.mpris.MediaPlayer2.mpd
        ExecStart = "${pkgs.mpd-mpris}/bin/mpd-mpris -no-instance -network unix -host %t/mpd/socket";
        Restart = "on-failure";
        RestartSec = "2s";
      };
      Install.WantedBy = [ "default.target" ];
    };

    bliss-sync = {
      Unit = {
        Description = "Keep blissify database in sync with MPD";
        After = [ "mpd.service" ];
        Requires = [ "mpd.service" ];
        PartOf = [ "mpd.service" ];
      };
      Service = {
        Environment = [ "MPD_HOST=%t/mpd/socket" ];
        ExecStartPre = "${pkgs.coreutils}/bin/mkdir -p %h/.local/share/bliss-rs";
        ExecStart = "${blissSync}/bin/bliss-sync";
        Restart = "on-failure";
        RestartSec = "10s";
      };
      Install.WantedBy = [ "default.target" ];
    };
  };
}
