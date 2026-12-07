{
  pkgs,
  lib,
  inputs,
  nixpkgs-pinned-kernel,
  ccache,
  ...
}:

let
  ubootAsahiFix = final: prev: {
    uboot-asahi = prev.uboot-asahi.overrideAttrs (old: {
      makeFlags = (old.makeFlags or [ ]) ++ [ "DTC=${final.buildPackages.dtc}/bin/dtc" ];
    });
  };
  fexOverlay = final: prev: {
    fex = ccache.withCmakeLauncher final (
      prev.fex.overrideAttrs (oldAttrs: {
        patches = builtins.filter (
          p:
          (p.url or "")
          != "https://github.com/FEX-Emu/FEX/commit/e1ae133ddd31959b9050b619714950996f21c4ac.patch"
        ) (oldAttrs.patches or [ ]);

        postPatch = (oldAttrs.postPatch or "") + ''
          substituteInPlace CMakeLists.txt \
            --replace-fail "DEPENDS guest-libs-32" "" \
            --replace-fail "DEPENDS guest-libs" ""
        '';
      })
    );
  };
in
{
  nixpkgs.overlays = [
    ubootAsahiFix
    fexOverlay
  ];

  boot.kernelPackages = lib.mkForce (
    let
      pinnedPkgs = import nixpkgs-pinned-kernel {
        system = "aarch64-linux";
        config.allowUnfree = true;
        overlays = [
          ccache.overlay
          inputs.nixos-apple-silicon.overlays.apple-silicon-overlay
          ubootAsahiFix
        ];
      };
    in
    pinnedPkgs.linux-asahi
  );

  environment = {
    systemPackages = with pkgs; [
      asahi-bless
      asahi-btsync
      asahi-wifisync
      muvm
      # TODO: See if this can be used without wayland
      (ccache.withSccache pkgs (
        callPackage ../../pkgs/naev/naev.nix {
          scalefactorPatch = true;
          stdenv = ccache.stdenv pkgs;
        }
      ))
      (pkgs.writeShellScriptBin "steam-tty" ''
        exec ${pkgs.cage}/bin/cage -s -- steam-asahi "$@"
      '')
      #nvimpager
    ];

    sessionVariables = {
      BTRY_DEV = "macsmc-battery";
    };
  };

  # steam-asahi module needs the gtk problem handler set to not abort as it does naturally
  programs.steam-asahi.enable = true;
  nixpkgs.config.problems.handlers = {
    "gtk+".broken = "warn";
  };

  nix.settings = {
    extra-substituters = [
      "https://nixos-apple-silicon.cachix.org"
    ];
    extra-trusted-public-keys = [
      "nixos-apple-silicon.cachix.org-1:8psDu5SA5dAD7qA0zMy5UT292TxeEPzIz8VVEr2Js20="
    ];
    system-features = [
      "gccarch-apple-m1"
    ];
  };

  hardware.asahi = {
    enable = true;
    peripheralFirmwareDirectory = ../../firmware;
    setupAsahiSound = true;
  };

  boot.loader.efi.canTouchEfiVariables = false;
}
