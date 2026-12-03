{ pkgs, userName, ... }:

let
  ttyOnly = import ../lib/ttyOnly.nix { inherit pkgs; };

  # thd is a system service, so its commands have no session environment
  # (no XDG_RUNTIME_DIR / MPD_HOST)
	# It does run as ${userName} though, so we work out the users MPD socket from the uid at call time
  mpcCtl = pkgs.writeShellScript "mpc-ctl" ''
    export MPD_HOST="/run/user/$(${pkgs.coreutils}/bin/id -u)/mpd/socket"
    exec ${pkgs.mpc}/bin/mpc -q "$@"
  '';

  # NOTE: Find the right name for a key with:  sudo thd --dump /dev/input/event*
  mediaKey = key: mpcCmd: {
    keys = [ key ];
    event = "press";
    cmd = "${mpcCtl} ${mpcCmd}";
  };
in
{

  # Global hotkeys that work on any VT
  # Reads evdev directly
  # NOTE: Avoid Alt+SysRq, that is the kernels Magic SysRq combo
  services.triggerhappy = {
    enable = true;
    user = userName;
    bindings = [
      {
        keys = [
          "L"
          "LEFTMETA"
          "LEFTCTRL"
        ];
        event = "press";
        cmd = "${ttyOnly} ${pkgs.systemd}/bin/loginctl lock-session";
      }

      (mediaKey "PLAYPAUSE" "toggle") # XF86AudioPlay
      (mediaKey "NEXTSONG" "next") # XF86AudioNext
      (mediaKey "PREVIOUSSONG" "prev") # XF86AudioPrev

      # Some keyboards/Bluetooth headsets send these instead
      (mediaKey "PLAYCD" "toggle")
      (mediaKey "PAUSECD" "pause")
      (mediaKey "STOPCD" "stop")
    ];
  };
}
