{
  config,
  pkgs,
  userName,
  lib,
  ...
}:

let
  usbUuid = "741b7183-5c02-4151-afae-a72bf836e031";
  mapperName = "agenix-master-usb";
  mountPoint = "/mnt/agenix-master-usb";
  keyFile = "${mountPoint}/agenix-master.txt";

  # Host keys, same selection agenix uses for its own default
  hostKeyPaths = map (k: k.path) (
    lib.filter (k: k.type == "ed25519" || k.type == "rsa") config.services.openssh.hostKeys
  );

  sudo = "/run/wrappers/bin/sudo"; # setuid wrapper, the store copy wont work
  cryptsetup = "${pkgs.cryptsetup}/bin/cryptsetup";
  mount = "${pkgs.util-linux}/bin/mount";
  umount = "${pkgs.util-linux}/bin/umount";
  mountpoint = "${pkgs.util-linux}/bin/mountpoint";

  # agenix-usb open -> unlock + mount read-only (no-op if the stick is absent)
  # agenix-usb close -> unmount + lock
  # Neither subcommand ever fails the caller, no stick / wrong password just
  # means agenix falls back to the host keys
  agenix-usb = pkgs.writeShellScriptBin "agenix-usb" ''
    dev=/dev/disk/by-uuid/${usbUuid}
    map=/dev/mapper/${mapperName}

    function log() {
    	echo "[agenix-usb] $1"
    }

    case "''${1:-}" in
      open)
        if [ ! -e "$dev" ]; then
          log "stick not present, using host keys"
          exit 0
        fi
        if [ ! -e "$map" ]; then
          log "unlocking master USB..."
          ${sudo} ${cryptsetup} open --type luks "$dev" ${mapperName} \
            || { log "unlock failed, using host keys"; exit 0; }
        fi
        if ! ${mountpoint} -q ${mountPoint}; then
          ${sudo} ${mount} -o ro,nodev,nosuid,noexec "$map" ${mountPoint} \
            || { log "mount failed, using host keys"; exit 0; }
        fi
        ${sudo} ${pkgs.coreutils}/bin/test -r ${keyFile} \
          && log "master key ready" \
          || log "${keyFile} missing on stick, using host keys"
        ;;
      close)
        ${mountpoint} -q ${mountPoint} && ${sudo} ${umount} ${mountPoint}
        [ -e "$map" ] && ${sudo} ${cryptsetup} close ${mapperName}
        exit 0
        ;;
      *)
        echo "usage: agenix-usb {open|close}" >&2
        exit 2
        ;;
    esac
  '';
in
{
  environment.systemPackages = [ agenix-usb ];

  # Mount point for the script above (nothing is mounted here automatically)
  systemd.tmpfiles.rules = [ "d ${mountPoint} 0700 root root -" ];

  age = {
    # Lists from different modules are concatenated in module order
    # mkBefore pins the USB key to the front wherever the other entries come from
    identityPaths = lib.mkMerge [
      (lib.mkBefore [ keyFile ])
      hostKeyPaths
    ];

    secrets = {
      "${userName}-passwd".file = ../secrets/${userName}-passwd-hash.age;
      gh-pat = {
        file = ../secrets/gh-pat.age;
        owner = userName;
      };
      dc-tkn = {
        file = ../secrets/dc-tkn.age;
        owner = userName;
      };
    };
  };
}
