{ pkgs }:

let
  mpdEnv = import ./mpd-env.nix;
  blissify = pkgs.callPackage ./blissify.nix { };
  blissify-unwrapped = blissify.passthru.blissify-unwrapped;
in

# Keeps blissifys database in step with MPDs
# Resolves the MPD socket itself (see mpd-env.nix), so the systemd unit that runs
# it only needs After=/BindsTo=mpd.service and no Environment= lines
pkgs.writeShellApplication {
  name = "bliss-sync";
  runtimeInputs = with pkgs; [
    mpc
    blissify-unwrapped
    coreutils
    util-linux
  ];
  text = ''
    ${mpdEnv.shellEnv}

    cfg="$HOME/.local/share/bliss-rs/config.json"

    bliss_sync() {
      if [ -f "$cfg" ]; then
        nice -n 19 ionice -c 3 blissify update
      else
        # On first run we analyse the whole library (which can take a while)
        # If this is interrupted halfway, the next update picks up the rest
        nice -n 19 ionice -c 3 blissify init "$HOME/Music"
      fi
    }

    echo "[$(date -Is)] startup sync"
    mpc --wait update || true # make sure MPD has seen files added while it was off
    bliss_sync || true

    # MPD emits a database event whenever an update finishes
    # (inotify-triggered or manual), so no extra file watcher is needed.
    mpc idleloop database | while read -r _; do
      # Debounce
      while read -r -t 10 _; do :; done
      echo "[$(date -Is)] database changed, syncing"
      bliss_sync || true
    done
  '';
}
