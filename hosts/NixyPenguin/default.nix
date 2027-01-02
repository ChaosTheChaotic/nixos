{
  pkgs,
  lib,
  inputs,
  nixpkgs-pinned-kernel,
  ccache,
  arch,
  ...
}:

{
  boot.kernelPackages = lib.mkForce (
    let
      pinnedPkgs = import nixpkgs-pinned-kernel {
        system = "aarch64-linux";
        config.allowUnfree = true;
        overlays = [
          ccache.overlay
          inputs.nixos-apple-silicon.overlays.apple-silicon-overlay
        ];
      };

      optimizedKernel = pinnedPkgs.linux-asahi.kernel.overrideAttrs (old: {
        env = (old.env or { }) // {
          KCFLAGS = arch.nixCflags;
          KCPPFLAGS = arch.nixCflags;
          KRUSTFLAGS = arch.rustFlags;
        };

        postPatch = (old.postPatch or "") + ''
          # Rewrite ".cpu <base>+<ext>" inline asm directives to ".arch_extension <ext>"
          # so PAuth survives when building with -mcpu=apple-m1.
          grep -rl --include='*.c' --include='*.h' -E '\.cpu[[:space:]]+generic\+lse' . \
            | while IFS= read -r f; do
                sed -i -E 's/\.cpu[[:space:]]+generic\+lse/.arch_extension lse/g' "$f"
              done
        '';
      });
    in
    pinnedPkgs.linuxPackagesFor optimizedKernel
  );

  environment = {
    systemPackages = with pkgs; [
      asahi-bless
      asahi-btsync
      asahi-wifisync
      muvm
      (inputs.cursix.lib.wrapWithCursix {
        inherit pkgs;
        package = ccache.withSccache pkgs (
          arch.withAll (
            callPackage ../../pkgs/naev/naev.nix {
              scalefactorPatch = true;
              stdenv = ccache.stdenv pkgs;
              softwareCursor = true;
            }
          )
        );
      })
      (pkgs.writeShellScriptBin "steam-tty" ''
        cageRun steam-asahi "$@"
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
    peripheralFirmwareDirectory =
      (fetchTree {
        type = "path";
        path = "/boot/vendorfw/";
        narHash = "sha256-ISgRQRTk6cY9HpSRQHYV0fzIqcxKN/RYtSONVhiv2gY=";
      }).outPath;
    setupAsahiSound = true;
  };

  boot.loader.efi.canTouchEfiVariables = false;
}
