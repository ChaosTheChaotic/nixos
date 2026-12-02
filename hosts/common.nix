{
  config,
  pkgs,
  inputs,
  consts,
  userName,
  ccache,
  ...
}:

let
  customScripts = pkgs.callPackage ../pkgs/scripts.nix { };
  extraFonts = pkgs.callPackage ../pkgs/fonts.nix {
    stdenvNoCC = pkgs.stdenvNoCC;
    lib = pkgs.lib;
    findutils = pkgs.findutils;
  };
in
{

  imports = [
    ../modules/bcon/bcon-module.nix
    ../modules/syncthing.nix
    ../modules/stylix.nix
    ../modules/palette.nix
    ../modules/ccache.nix
    ../modules/yacht-bcon
    ../modules/capture/capture.nix
    ../modules/keybinds.nix
    ./common-age.nix
  ];

  environment = {
    systemPackages = with pkgs; [
      customScripts
      openssl.dev
      man-pages
      man-pages-posix
      brightnessctl
      pamixer
      bluez
      bluetui
      unp
      cmake
      ffmpeg
      wireguard-tools
      usbutils
      glib-networking
      gdb
      gnupg
      ncdu
      vlc
      chafa
      xxd
      go
      inputs.rose-pine-hyprcursor.packages.${pkgs.stdenv.hostPlatform.system}.default
      android-tools
      xdg-desktop-portal-termfilechooser
      inotify-tools
      jq
      curl
      nix-output-monitor
      inputs.dix.packages.${pkgs.stdenv.hostPlatform.system}.default
      inputs.nixtopsy.packages.${pkgs.stdenv.hostPlatform.system}.default
    ];
    shells = with pkgs; [ zsh ];
    sessionVariables.NIXOS_OZONE_WL = "1";
    variables = {
      PKG_CONFIG_PATH = "${pkgs.openssl.dev}/lib/pkgconfig";
      C_INCLUDE_PATH = "${pkgs.openssl.dev}/include";
      XDG_DATA_DIRS = [
        "${pkgs.hyprland}/share"
      ];
    }
    // consts;

    etc."xdg/xdg-desktop-portal-termfilechooser/config".text = ''
      [filechooser]
      cmd = ${customScripts}/bin/_termfp.sh
      default_dir = /tmp
    '';
  };

  fonts = {
    fontconfig.enable = true;
    packages = with pkgs; [
      extraFonts
      nerd-fonts.jetbrains-mono
      nerd-fonts.fira-code
      nerd-fonts.fira-mono
      noto-fonts-color-emoji
      fantasque-sans-mono
    ];
  };

  nixpkgs = {
    config.allowUnfree = true;
    overlays = [
      inputs.nur.overlays.default
    ];
  };

  nix = {
    extraOptions = ''
      !include ${config.age.secrets.gh-pat.path}
    '';

    optimise = {
      automatic = true;
      dates = [ "15:15" ];
    };
    settings = {
      extra-substituters = [
        "https://vicinae.cachix.org"
        "https://install.determinate.systems"
        "https://nix-community.cachix.org"
      ];
      extra-trusted-public-keys = [
        "vicinae.cachix.org-1:1kDrfienkGHPYbkpNj1mWTr7Fm1+zcenzgTizIcI3oc="
        "cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM="
        "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      ];

      experimental-features = [
        "nix-command"
        "flakes"
        "build-time-fetch-tree"
      ];
      system-features = [
        "big-parallel"
        "benchmark"
      ];
      flake-registry = "";
      nix-path = [ "nixpkgs=${inputs.nixpkgs}" ];
      max-jobs = "auto";
      cores = 0;
    };
    registry.nixpkgs.flake = inputs.nixpkgs;
  };

  hardware = {
    enableRedistributableFirmware = true;
    bluetooth = {
      enable = true;
      powerOnBoot = true;
      settings = {
        General = {
          Experimental = true;
          FastConnectable = false;
        };
        Policy = {
          AutoEnable = true;
        };
      };
    };
  };

  boot = {
    loader.systemd-boot.enable = true;
    kernelParams = [
      "zswap.enabled=1"
      "zswap.compressor=zstd"
      "zswap.zpool=zsmalloc"
      "zswap.max_pool_percent=25"
    ];
  };

  systemd = {
    settings.Manager = {
      DefaultTimeoutStartSec = "90s";
    };
    user.tmpfiles.rules = [
      "d %h/.config/xdg-desktop-portal-termfilechooser 0755 - - - -"
      "L+ %h/.config/xdg-desktop-portal-termfilechooser/config - - - - /etc/xdg/xdg-desktop-portal-termfilechooser/config"
    ];
    services = {
      physlock = {
        restartIfChanged = false;
        stopIfChanged = false;
      };
      lock-on-logind-lock = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.Restart = "always";
        script = ''
          ${pkgs.dbus}/bin/dbus-monitor --system \
            "type='signal',interface='org.freedesktop.login1.Session',member='Lock'" |
          while read -r line; do
            case "$line" in *member=Lock*) ${pkgs.systemd}/bin/systemctl start physlock.service ;; esac
          done
        '';
      };
    };
    user.services = {
      xdg-desktop-portal-termfilechooser = {
        environment = consts;
        path = with pkgs; [
          inotify-tools
          coreutils
          gawk
          "/run/current-system/sw"
          "/etc/profiles/per-user/${userName}"
        ];
      };
      pipewire.wantedBy = [ "default.target" ];
      pipewire-pulse.wantedBy = [ "default.target" ];
      wireplumber.wantedBy = [ "default.target" ];
    };
  };

  system.autoUpgrade.enable = false;

  networking = {
    wireless.iwd = {
      enable = true;
      settings.General.EnableNetworkConfiguration = true;
    };
    networkmanager = {
      enable = true;
      wifi.backend = "iwd";
      dns = "none";
    };
    nameservers = [
      "1.1.1.1"
      "8.8.8.8"
      "9.9.9.9"
      "116.202.176.26"
    ];
  };

  services = {
    upower = {
      enable = true;
    };
    zerotierone = {
      enable = true;
      joinNetworks = [ "8d1c312afa2aad91" ];
    };
    pipewire = {
      enable = true;
      pulse.enable = true;
      alsa.enable = true;
      alsa.support32Bit = true;
    };
    flatpak.enable = true;
    openssh.enable = true;
    #kmscon = {
    #  enable = true;
    #  hwRender = true;
    #  config = {
    #    font-name = "JetBrainsMono Nerd Font Mono";
    #  };
    #};
    yacht-bcon.enable = true;
    physlock = {
      enable = true;
      allowAnyUser = true;
      muteKernelMessages = true;
    };
    logind.settings.Login = {
      HandleLidSwitch = "suspend";
      HandleLidSwitchExternalPower = "lock";
      HandleLidSwitchDocked = "ignore";
      IdleAction = "lock";
      IdleActionSec = "10min";
    };
  };

  time.timeZone = "Europe/London";

  security = {
    rtkit.enable = true;
    pam.loginLimits = [
      {
        domain = "@users";
        item = "nofile";
        type = "soft";
        value = "1048576";
      }
      {
        domain = "@users";
        item = "nofile";
        type = "hard";
        value = "1048576";
      }
    ];
  };

  programs = {
    zsh = {
      enable = true;
      interactiveShellInit = ''
        nix() {
          if [[ $1 == flake && ( $2 == update || $2 == lock ) ]]; then
            nixfup wrap "$@"
          else
            command nix "$@"
          fi
        }

        rb() {
          setopt localoptions pipefail
          local prev
          prev=$(readlink -f /nix/var/nix/profiles/system)
          systemd-inhibit --what=handle-lid-switch --why="NixOS rebuild" \
            nixos-rebuild switch --log-format internal-json --elevate=sudo --flake /etc/nixos |& nom --json
          local rc=$?
          if (( rc == 0 )) && command -v dix >/dev/null 2>&1; then
            dix diff "$prev" /run/current-system --full
          fi
          return $rc
        }
      '';
    };
    direnv = {
      enable = true;
      nix-direnv.enable = true;
    };
    java.enable = true;
    appimage = {
      enable = true;
      binfmt = true;
    };
    nix-ld = {
      enable = true;
      libraries = with pkgs; [
        zlib
        openssl
        stdenv.cc.cc.lib
      ];
    };
    hyprland = {
      enable = true;
      withUWSM = true;
      xwayland.enable = true;
    };
    kdeconnect.enable = true;
    git.enable = true;

    bcon = {
      enable = true;
      src = inputs.bcon;

      ttys = [
        "tty2"
        "tty3"
        "tty4"
      ];

      polkitPowerRules = true;
      disableBluezSeatMonitoring = true;
      settings = {
        font = {
          main = "JetBrainsMono NF";
          size = 21;
        };
        keybinds = {
          copy = [ "ctrl+shift+c" ];
          paste = [ "ctrl+shift+v" ];
          screenshot = [ "ctrl+shift+s" ];
          search = [ "ctrl+shift+f" ];
          scroll_up = [ "ctrl+shift+u" ];
          scroll_down = [ "ctrl+shift+d" ];
          split_right = [ "ctrl+shift+enter" ];
          split_down = [ "ctrl+shift+l" ];
          close_pane = [ "ctrl+shift+w" ];
          pane_left = [ "ctrl+w+left" ];
          pane_right = [ "ctrl+w+right" ];
          pane_down = [ "ctrl+w+down" ];
          pane_up = [ "ctrl+w+up" ];
        };
        paths.screenshot_dir = "~/Screenshots";
      };
    };
    yacht.enable = true;
    framebuffer-browser = {
      enable = true;
      source = inputs.fbb;
      pointerSpeed = -0.7;
      settings = {
        adblockTtlHours = 48;
        fileChooser = "terminal";
      };
      package = inputs.yacht.lib.wrapQtApp pkgs {
        package = ccache.withCcache pkgs (inputs.fbb.packages.${pkgs.stdenv.hostPlatform.system}.default);
      };
      extensions = [ inputs.return-youtube-dislike ];
      env.QTWEBENGINE_CHROMIUM_FLAGS = "--force-dark-mode --enable-features=WebContentsForceDark";
    };
    ccache.enable = true;
    nix-index-database = {
      enable = true;
      comma.enable = true;
    };
  };

  users.users.${userName} = {
    hashedPasswordFile = config.age.secrets."${userName}-passwd".path;
    isNormalUser = true;
    extraGroups = [
      "wheel"
      "networkmanager"
      "adbusers"
      "video"
      "render"
      "input"
      "seat"
      "kvm"
      "tty"
      "audio"
      "usb"
    ];
    shell = pkgs.zsh;
  };

  xdg.portal = {
    enable = true;
    extraPortals = with pkgs; [
      xdg-desktop-portal-hyprland
      xdg-desktop-portal-gtk
      xdg-desktop-portal-termfilechooser
    ];
    config = {
      common = {
        default = [
          "hyprland"
          "gtk"
        ];
        "org.freedesktop.impl.portal.FileChooser" = [ "termfilechooser" ];
      };
    };
  };

  documentation = {
    enable = true;
    man.enable = true;
  };
}
