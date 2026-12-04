{
  pkgs,
  inputs,
  arch,
  ccache,
  ...
}:

let
  mpdPackage = pkgs.callPackage ../../pkgs/mpd-minimal.nix {
    inherit arch;
    mpdSrc = inputs.mpd;
    stdenv = ccache.stdenv pkgs;
  };

  blissSync = pkgs.callPackage ../../pkgs/bliss-sync.nix { };

  confTemplate = pkgs.writeText "mpd.conf.in" ''
        music_directory    "@HOME@/Music"
        playlist_directory "@DATA@/playlists"
        db_file            "@DATA@/database"
        state_file         "@DATA@/state"

        auto_update "yes"

    		# Dont start blasting music at login just because it was left playing last time
    		restore_paused "yes"

        bind_to_address "@SOCKET@"

        audio_output {
          type "pipewire"
          name "PipeWire Output"
        }
  '';

  mpdStart = pkgs.writeShellApplication {
    name = "mpd-start";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnused
    ];
    text = ''
      runtime="''${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is not set}/mpd"
      data="''${XDG_DATA_HOME:-$HOME/.local/share}/mpd"

      mkdir -p "$runtime" "$data/playlists" "$HOME/Music"
      rm -f "$runtime/socket"

      sed \
        -e "s|@SOCKET@|$runtime/socket|g" \
        -e "s|@DATA@|$data|g" \
        -e "s|@HOME@|$HOME|g" \
        ${confTemplate} > "$runtime/mpd.conf"

      exec ${mpdPackage}/bin/mpd --no-daemon --stderr "$runtime/mpd.conf"
    '';
  };

  mpdWaitSocket = pkgs.writeShellApplication {
    name = "mpd-wait-socket";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      sock="''${XDG_RUNTIME_DIR:?XDG_RUNTIME_DIR is not set}/mpd/socket"
      while [ ! -S "$sock" ]; do
				inotifywait -q -e create,moved_to --format '%f' "$(dirname "$sock")" |
					grep -Fxq "$(basename "$sock")" || exit 0
			done
    '';
  };
in
{
  config = {
    systemd.user.services = {
      mpd = {
        Unit = {
          Description = "Music Player Daemon";
          After = [ "pipewire.service" ];
        };
        Service = {
          Type = "simple";
          ExecStart = "${mpdStart}/bin/mpd-start";
          # For Type=simple, dependants wait for ExecStartPost to finish too
          ExecStartPost = "${mpdWaitSocket}/bin/mpd-wait-socket";
          Restart = "on-failure";
          RestartSec = 2;
        };
        Install.WantedBy = [ "default.target" ];
      };

      bliss-sync = {
        Unit = {
          Description = "Keep blissify's database in sync with MPD";
          Requires = [ "mpd.service" ];
          After = [ "mpd.service" ];
          # If mpd is stopped/restarted, follow it
          PartOf = [ "mpd.service" ];
        };
        Service = {
          ExecStart = "${blissSync}/bin/bliss-sync";
          # bliss-sync uses blissify-unwrapped + mpc, which both read MPD_HOST
          # %t is the users XDG_RUNTIME_DIR.
          Environment = [ "MPD_HOST=%t/mpd/socket" ];
          Restart = "on-failure";
          RestartSec = 10;
        };
        Install.WantedBy = [ "default.target" ];
      };
    };
  };
}
