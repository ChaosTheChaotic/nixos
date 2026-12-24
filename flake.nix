{
  description = "NixOS Config";

  inputs = {
    nixpkgs.url = "https://channels.nixos.org/nixos-unstable/nixexprs.tar.zst";
    nixpkgs-pinned-kernel.url = "github:NixOS/nixpkgs/d407951447dcd00442e97087bf374aad70c04cea";
    nixpkgs-master.url = "github:NixOS/nixpkgs/master";
    nixos-apple-silicon.url = "github:nix-community/nixos-apple-silicon/3902c801519264191a7c3dfec8dd1f9faeb38fd5"; # TODO: Check and remove lock on this and pinned kernel once binary cache is back
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    determinate.url = "https://flakehub.com/f/DeterminateSystems/determinate/*";
    nur = {
      url = "github:nix-community/NUR";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    agenix.url = "github:ryantm/agenix";
    f-sy-h = {
      url = "github:z-shell/F-Sy-H";
      flake = false;
    };
    clogite = {
      url = "github:chaosthechaotic/clogite";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    tereix = {
      url = "github:chaosthechaotic/tereix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    lovely-injector.url = "git+https://github.com/ethangreen-dev/lovely-injector?submodules=1";
    mpd = {
      url = "github:MusicPlayerDaemon/MPD";
      flake = false;
    };
    tree-sitter.url = "path:./pkgs/tree-sitter";
    ani-cli = {
      url = "github:pystardust/ani-cli";
      flake = false;
    };
    # TODO: Check if there is a way to run steam and games w/o a whole compositor
    steam-asahi = {
      url = "github:thatwhichisdev/steam-asahi";
      inputs.nixpkgs.follows = "nixpkgs-master";
    };
    bcon.url = "github:ChaosTheChaotic/bcon/personal";
    stylix.url = "github:nix-community/stylix";
    fbb = {
      url = "github:ChaosTheChaotic/framebuffer-browser";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    return-youtube-dislike = {
      url = "file+https://clients2.google.com/service/update2/crx?response=redirect&prodversion=131.0&acceptformat=crx2,crx3&x=id%3Dgebbhagfogifgggkldgodflihgfeippi%26uc";
      flake = false;
    };
    # TODO: Check how compatible this may be with whatever sober needs to run
    #nix-flatpak.url = "github:gmodena/nix-flatpak/?ref=latest";
    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    dix = {
      url = "github:manic-systems/dix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    rust-overlay.url = "github:oxalica/rust-overlay";
    nixtopsy.url = "github:manic-systems/nixtopsy";
    concord = {
      url = "github:chojs23/concord";
      inputs = {
        nixpkgs.follows = "nixpkgs";
        rust-overlay.follows = "rust-overlay";
      };
    };
    ltyr.url = "github:ChaosTheChaotic/ltyr";
    balatro.url = "path:./users/chaos/balatro";
    nvim = {
      url = "path:./users/chaos/nvim";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    yacht = {
      url = "github:ChaosTheChaotic/yacht";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      nixpkgs,
      nixos-apple-silicon,
      home-manager,
      agenix,
      steam-asahi,
      stylix,
      #nix-flatpak,
      determinate,
      nix-index-database,
      fbb,
      clogite,
      yacht,
      bcon,
      ...
    }@inputs:
    {
      nixosConfigurations =
        let
          userName = "chaos";
          consts = import ./modules/consts.nix { homeDir = "/home/${userName}"; };
          mkHost =
            {
              hostName,
              system,
              cpuArch,
              stateVersion,
              wg ? null, # { secretName, publicKey, endpoint }
              syncthing ? null, # { secretName } — cert at ./hosts/${hostName}/syncthing-cert.pem
              extraModules ? [ ],
              systemExtraSpecialArgs ? { },
            }:
            let
              master = import inputs.nixpkgs-master {
                inherit system;
                config.allowUnfree = true;
                overlays = [
                  (final: prev: {
                    pythonPackagesExtensions = prev.pythonPackagesExtensions ++ [
                      (python-final: python-prev: {
                        curl-cffi = python-prev.curl-cffi.overridePythonAttrs (oldAttrs: {
                          doCheck = false;
                        });
                      })
                    ];
                  })
                ];
              };
              unsupported = import inputs.nixpkgs {
                inherit system;
                config = {
                  allowUnfree = true;
                  allowUnsupportedSystem = true;
                };
              };
              sharedArgs = {
                inherit
                  inputs
                  master
                  unsupported
                  cpuArch
                  consts
                  userName
                  ;
                arch = import ./lib/arch.nix {
                  inherit (nixpkgs) lib;
                  inherit cpuArch;
                  isAarch64 = system == "aarch64-linux";
                };
                ccache = import ./lib/ccache.nix {
                  inherit (nixpkgs) lib;
                  enable = true;
                  cacheDir = "/var/cache/ccache";
                  maxSize = "10G";
                  compressionLevel = 5;
                };
              };

              hostDefaults =
                { config, lib, ... }:
                let
                  wgHelper = import ./modules/wireguard.nix;
                in
                lib.mkMerge [
                  {
                    networking.hostName = hostName;
                    system.stateVersion = stateVersion;
                  }
                  (lib.mkIf (wg != null) {
                    age.secrets.${wg.secretName}.file = ./secrets/${wg.secretName}.age;
                    networking.wg-quick.interfaces = wgHelper.mkWgInterface {
                      privateKeyPath = config.age.secrets.${wg.secretName}.path;
                      publicKey = wg.publicKey;
                      endpoint = wg.endpoint;
                    };
                  })
                  (lib.mkIf (syncthing != null) {
                    age.secrets.syncthing-key.file = ./secrets/${syncthing.secretName}.age;
                    services.syncthing.cert = "${./hosts/${hostName}/syncthing-cert.pem}";
                  })
                ];
            in
            nixpkgs.lib.nixosSystem {
              inherit system;
              specialArgs =
                sharedArgs // { wgHelper = import ./modules/wireguard.nix; } // systemExtraSpecialArgs;
              modules = [
                ./hosts/common.nix
                ./hosts/${hostName}/default.nix
                ./hosts/${hostName}/hardware-configuration.nix
                hostDefaults
                agenix.nixosModules.default
                determinate.nixosModules.default
                stylix.nixosModules.stylix
                fbb.nixosModules.default
                #nix-flatpak.nixosModules.nix-flatpak
                nix-index-database.nixosModules.default
                yacht.nixosModules.default
                bcon.nixosModules.bcon
                home-manager.nixosModules.home-manager
                {
                  home-manager.useGlobalPkgs = true;
                  home-manager.useUserPackages = true;
                  home-manager.extraSpecialArgs = sharedArgs;
                  home-manager.sharedModules = [
                    clogite.homeManagerModules.default
                    yacht.homeManagerModules.default
                  ];
                  home-manager.users.${userName} = import ./users/${userName}/home.nix;
                }
              ]
              ++ extraModules;
            };
        in
        {
          "Nixpad" = mkHost {
            hostName = "Nixpad";
            system = "x86_64-linux";
            cpuArch = "skylake";
            stateVersion = "26.05";
            wg = {
              secretName = "wg-priv-thinker";
              publicKey = "JB84ctFi3l+gxJxr/kwYXlKwLcmqWxuuLBkpE1anmgo=";
              endpoint = "195.242.214.194:51820";
            };
            syncthing = {
              secretName = "syncthing-key-thinker";
            };
          };

          "NixyPenguin" = mkHost {
            hostName = "NixyPenguin";
            system = "aarch64-linux";
            cpuArch = "apple-m1";
            stateVersion = "25.11";
            wg = {
              secretName = "wg-priv-asahi";
              publicKey = "KiCvg9+bh7/ssQDALW3uXSTLaURS3mgZdi/O9CxlFXo=";
              endpoint = "79.127.254.65:51820";
            };
            syncthing = {
              secretName = "syncthing-key-asahi";
            };
            extraModules = [
              nixos-apple-silicon.nixosModules.apple-silicon-support
              steam-asahi.nixosModules.default
            ];
            systemExtraSpecialArgs = { inherit (inputs) nixpkgs-pinned-kernel; };
          };
        };
    };
}
