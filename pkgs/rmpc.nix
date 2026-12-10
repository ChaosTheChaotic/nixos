{ pkgs }:

let
  mpdEnv = import ./mpd-env.nix;
in
pkgs.writeShellApplication {
  name = "rmpc";

  runtimeInputs = [
    pkgs.rmpc
    pkgs.coreutils
  ];

  text = ''
    ${mpdEnv.shellEnv}

    mkdir -p ~/.lyrics
    mkdir -p /tmp/rmpc/cache

    # Decide whether to inject --address
    # --clean must be the only argument
    # Respect a user-provided -a/--address (clap would reject a duplicate)
    inject_address=1
    for arg in "$@"; do
      case "$arg" in
        --clean)      inject_address=0 ;;
        -a|--address) inject_address=0 ;;
        --address=*)  inject_address=0 ;;
        -a?*)         inject_address=0 ;;   # -aVALUE form
      esac
    done

    rmpc_args=()
    if [ "$inject_address" -eq 1 ]; then
      # Only a local socket can be checked up front; host:port is passed straight through
      case "$MPD_HOST" in
        /*)
          if [ ! -S "$MPD_HOST" ]; then
            echo "MPD socket not found at $MPD_HOST" >&2
            echo "Is the daemon running?  systemctl --user status mpd" >&2
            exit 1
          fi
          ;;
      esac
      rmpc_args+=(--address "$MPD_HOST")
    fi
    rmpc_args+=("$@")

    exec ${pkgs.rmpc}/bin/rmpc "''${rmpc_args[@]}"
  '';
}
