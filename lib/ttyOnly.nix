{ pkgs }:
pkgs.writeShellScript "tty-only" ''
  sid=$(${pkgs.systemd}/bin/loginctl show-seat seat0 -p ActiveSession --value 2>/dev/null)
  if [ -n "$sid" ]; then
    type=$(${pkgs.systemd}/bin/loginctl show-session "$sid" -p Type --value 2>/dev/null)
    case "$type" in
      wayland|x11|mir) exit 0 ;;
    esac
  fi
  exec "$@"
''
