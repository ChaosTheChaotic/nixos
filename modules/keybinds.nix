{ pkgs, userName, ... }:

let
  ttyOnly = import ../lib/ttyOnly.nix { inherit pkgs; };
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
    ];
  };
}
