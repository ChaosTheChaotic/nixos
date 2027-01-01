{
  pkgs,
  lib,
  inputs,
  arch,
  userName,
  ccache,
  osConfig,
  master,
  ...
}:

let
  rmpc-custom = pkgs.callPackage ../../pkgs/rmpc.nix { };
  tereix = ccache.withCcache pkgs (
    arch.withCflags inputs.tereix.packages.${pkgs.stdenv.hostPlatform.system}.default
  );
  nixSearch = pkgs.writeShellScriptBin "ns" ''
    exec nix-search-tv print | ${pkgs.fzf}/bin/fzf \
      --preview 'nix-search-tv preview {}' \
      --scheme history \
      --bind 'ctrl-y:execute-silent(nix-search-tv source {} | yacht copy 2>/dev/null || true)'
  '';

  rustToolchain = (
    (pkgs.extend (inputs.rust-overlay.overlays.default)).rust-bin.stable.latest.default.override {
      extensions = [
        "rust-src"
        "rust-analyzer"
      ];
    }
  );
in
{
  imports = [
    ./shell.nix
    ./cli.nix
    ./rmpc.nix
    ./mpd.nix
    ./music-rename.nix
    ./sysstat.nix
    ./balatro/balatro.nix
    ./stylix.nix
    ../../modules/palette.nix
  ];

  config = {
    home = {
      username = "${userName}";
      homeDirectory = "/home/${userName}";
      stateVersion = "25.11";
      packages = with pkgs; [
        # Development
        gcc
        zip
        unzip
        file
        which
        rsync
        pnpm
        nodejs
        gnumake
        lua
        luarocks
        clang-tools
        rustup
        pkg-config
        openssl
        nixfmt
        typescript
        zig
        master.odin
        license-generator

        # Utilities
        scrcpy
        tesseract
        mpv
        imagemagick
        master.spotdl
        libnotify
        sd
        master.yt-dlp
        kdePackages.bluez-qt
        (master.ani-cli.overrideAttrs (oldAttrs: {
          runtimeInputs = (oldAttrs.runtimeInputs or [ ]) ++ [
            botan3
          ];
          src = inputs.ani-cli;
        }))
        git-filter-repo
        nix-prefetch-github
        shellcheck
        nixSearch
        libqalculate

        # Custom Inputs
        (ccache.withCcache pkgs (
          arch.withAll inputs.tree-sitter.packages.${pkgs.stdenv.hostPlatform.system}.default
        ))
        tereix
        (ccache.withSccache pkgs (
          arch.withRustFlags inputs.ltyr.packages.${pkgs.stdenv.hostPlatform.system}.default
        ))
        rmpc-custom

        (inputs.nvim.lib.mkNvim {
          inherit pkgs master tereix;
          balatroLsp = true;
        })

        (pkgs.callPackage ../../pkgs/blissify.nix { })
      ];

      activation.linkNixRustToolchain = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
        ${pkgs.rustup}/bin/rustup toolchain link nix ${rustToolchain} || \
          echo "Warning: could not register Nix toolchain with rustup" >&2
        ${pkgs.rustup}/bin/rustup default nix || \
          echo "Warning: could not set nix as default rustup toolchain" >&2
      '';
    };

    programs = {
      home-manager.enable = true;
      yacht = {
        enable = true;
        ttyWrap = true;
        handoff = [
          "fbbrowser"
          "naev"
        ];
      };
      clogite = {
        enable = true;
        keepHistfile = false;
        modifyZshAutosuggestions = true;
        package = (
          ccache.withZigCache (
            ccache.withSccache pkgs (
              inputs.clogite.packages.${pkgs.stdenv.hostPlatform.system}.default.overrideAttrs (oldAttrs: {
                env = (oldAttrs.env or { }) // {
                  RUSTFLAGS = arch.rustFlags;
                };

                zigBuildTarget = arch.zigTarget;

                zigBuildFlags = builtins.filter (flag: !(lib.hasPrefix "-Dcpu=" flag)) (
                  oldAttrs.zigBuildFlags or [ ]
                );
              })
            )
          )
        );
      };
      concord =
        let
          mpvBcon = pkgs.writeShellScriptBin "mpv" ''
            active_tty=$(cat /sys/class/tty/tty0/active 2>/dev/null)
            if [ -n "$active_tty" ] && [ -S "/run/bcon/handoff-$active_tty.sock" ] && [ -z "$WAYLAND_DISPLAY$DISPLAY" ]; then
              exec bcon handoff --input none --stop-keys q,esc -- \
                ${pkgs.mpv}/bin/mpv --vo=gpu --gpu-context=drm "$@"
            fi
            exec ${pkgs.mpv}/bin/mpv "$@"
          '';

          # SCR_PORTAL=0 concord: never use the console portal
          # SCR_PORTAL=1 concord: force it
          portalGate = ''
            case "''${SCR_PORTAL:-auto}" in
              1) scr_portal=1 ;;
              0) scr_portal= ;;
              *) if [ -z "''${WAYLAND_DISPLAY:-}''${DISPLAY:-}" ]; then scr_portal=1; else scr_portal=; fi ;;
            esac
            if [ -n "$scr_portal" ] && [ -z "''${SCR_PORTAL_ACTIVE:-}" ]; then
              export SCR_PORTAL_ACTIVE=1
              exec ${osConfig.capture.portalRun}/bin/scr-portal-run "$0" "$@"
            fi
          '';
        in
        {
          enable = true;
          package = pkgs.symlinkJoin {
            name = "concord-with-token";
            paths = [
              (ccache.withSccache pkgs (
                arch.withRustFlags (
                  inputs.concord.packages.${pkgs.stdenv.hostPlatform.system}.default.overrideAttrs (old: {
                    patches = (old.patches or [ ]) ++ [ ../../patches/concord-spoof-windows.patch ];
                    # The tests assert the host OS
                    doCheck = false;
                  })
                )
              ))
            ];
            buildInputs = [ pkgs.makeWrapper ];
            postBuild = ''
              wrapProgram $out/bin/concord \
                --run 'set -a; source ${osConfig.age.secrets.dc-tkn.path}; set +a' \
                --run ${lib.escapeShellArg portalGate} \
                --prefix PATH : ${mpvBcon}/bin
            '';
          };
          settings = {
            display = {
              image_protocol = "kitty";
              show_avatars = true;
              show_images = true;
              show_custom_emoji = true;
              media_playback = true;
            };
            composer = {
              emojis_as_links = true;
            };
            updates.check_for_updates = false; # Manage through nix
            presence.share_rich_presence = false;
            voice = {
              self_mute = true;
              allow_microphone_transmit = true;
            };
          };
        };
      nix-search-tv = {
        enable = true;
        enableTelevisionIntegration = false;
        settings = {
          indexes = [
            "nixpkgs"
            "home-manager"
            "nixos"
          ];
        };
      };
    };

    xdg.configFile."concord/config.toml".force = lib.mkForce true; # Fix for nix complaining that the folder will be clobbered every time

    systemd.user.settings = {
      Manager = {
        DefaultLimitNOFILE = "524288";
      };
    };
  };
}
