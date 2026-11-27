{
  lib,
  pkgs,
  scr,
}:

let
  daemon = pkgs.stdenv.mkDerivation {
    pname = "scr-portal";
    version = "0.1.0";

    src = lib.fileset.toSource {
      root = ./.;
      fileset = lib.fileset.unions [
        ./scr-portal.c
        ./pam.h
      ];
    };

    nativeBuildInputs = [ pkgs.pkg-config ];
    buildInputs = with pkgs; [
      systemd # libsystemd for sd-bus
      pipewire # libpipewire (+ libspa)
    ];

    buildPhase = ''
      runHook preBuild
      $CC -std=gnu11 -O2 -Wall -Wextra \
        -DSCR_BIN='"${scr}/bin/scr"' \
        scr-portal.c -o scr-portal \
        $(pkg-config --cflags --libs libsystemd libpipewire-0.3)
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm755 scr-portal $out/libexec/scr-portal
      runHook postInstall
    '';

    meta = {
      description = "ScreenCast portal for the Linux console, backed by kmsgrab";
      mainProgram = "scr-portal";
      platforms = lib.platforms.linux;
    };
  };

  # D-Bus activation file for the private bus only (not installed system-wide)
  serviceDir = pkgs.writeTextDir "share/dbus-1/services/org.freedesktop.portal.Desktop.service" ''
    [D-BUS Service]
    Name=org.freedesktop.portal.Desktop
    Exec=${daemon}/libexec/scr-portal
  '';

  # Minimal session-bus policy, same-uid only (EXTERNAL auth), and only our service dir,
  # so the real session's services (the real xdg-desktop-portal included) are not visible
  busConf = pkgs.writeText "scr-portal-bus.conf" ''
    <!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
     "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
    <busconfig>
      <type>session</type>
      <keep_umask/>
      <listen>unix:tmpdir=/tmp</listen>
      <auth>EXTERNAL</auth>
      <servicedir>${serviceDir}/share/dbus-1/services</servicedir>
      <policy context="default">
        <allow send_destination="*" eavesdrop="true"/>
        <allow eavesdrop="true"/>
        <allow own="*"/>
      </policy>
    </busconfig>
  '';

  # dbus-daemon logs to stderr, which would land on the TUI. Send it (and, by inheritance,
  # the activated scr-portal and its ffmpeg) to a log file instead
  busDaemon = pkgs.writeShellScript "scr-portal-dbus-daemon" ''
    log="''${XDG_STATE_HOME:-$HOME/.local/state}/scr/portal.log"
    mkdir -p "$(dirname "$log")"
    exec ${pkgs.dbus}/bin/dbus-daemon "$@" 2>>"$log"
  '';

  run = pkgs.writeShellScriptBin "scr-portal-run" ''
    # scr-portal-run CMD [ARGS...]
    # Run CMD on a private session bus whose ScreenCast portal captures the console
    exec ${pkgs.dbus}/bin/dbus-run-session \
      --dbus-daemon=${busDaemon} \
      --config-file=${busConf} \
      -- "$@"
  '';
in
{
  inherit daemon run;
}
