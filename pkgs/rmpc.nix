{ pkgs }:

pkgs.writeShellApplication {
  name = "rmpc";

  runtimeInputs = [
    pkgs.rmpc
    pkgs.coreutils
  ];

  text = ''
    RUNTIME_DIR="''${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
    SOCKET="$RUNTIME_DIR/mpd/socket"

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
      if [ ! -S "$SOCKET" ]; then
        echo "MPD socket not found at $SOCKET" >&2
        echo "Is the daemon running?  systemctl --user status mpd" >&2
        exit 1
      fi
      export MPD_HOST="$SOCKET"
      rmpc_args+=(--address "$SOCKET")
    fi
    rmpc_args+=("$@")

    exec ${pkgs.rmpc}/bin/rmpc "''${rmpc_args[@]}"
  '';
}
