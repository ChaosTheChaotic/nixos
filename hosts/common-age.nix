{
  config,
  pkgs,
  inputs,
  userName,
  lib,
  ...
}:

let
  usbUuid = "741b7183-5c02-4151-afae-a72bf836e031";
  mapperName = "agenix-master-usb";
  mountPoint = "/mnt/agenix-master-usb";
  keyFile = "${mountPoint}/agenix-master.txt";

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

  cfg = config.age.smartRekey;

  # Rules file, as a path relative to the flake root. It is derived from the real
  # path (not retyped) so the Nix side and the shell side cant drift apart
  # Relative on purpose: at runtime it is resolved against the live checkout,
  # because a store copy can't be written back to
  rulesFile = ../secrets/agenix-rules.nix;
  rulesRel = lib.removePrefix "./" (lib.path.removePrefix ../. rulesFile);

  # The agenix CLI exactly as the flake input ships it. It is deliberately NOT
  # overridden to use config.age.ageBin / pkgs.age: agenix's bundled age (1.3.x)
  # still writes the legacy p256tag stanza for the age1tag1... TPM recipient,
  # while age >= 1.4 writes p256tagv2, which age-plugin-tpm cannot decrypt yet
  # (Foxboron/age-plugin-tpm#51). Revisit once the plugin supports v2
  agenixBin = "${inputs.agenix.packages.${pkgs.stdenv.hostPlatform.system}.default}/bin/agenix";

  # agenix-rekey-usb [agenix args...]
  # Unlocks the master USB, stages the master key somewhere private and volatile,
  # then runs `agenix --rekey` with it as the identity
  # The master key is a recipient of every secret
  # So this host can decrypt, and re-encrypt to the rules real recipients
  # Secrets that only another host could normally read
  agenix-rekey-usb = pkgs.writeShellApplication {
    name = "agenix-rekey-usb";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
            rules_rel=${lib.escapeShellArg rulesRel}
            flake_dir=${lib.escapeShellArg cfg.flakeDir}
            key_file=${lib.escapeShellArg keyFile}

            log() { echo "[agenix-rekey] $*"; }
            die() { echo "[agenix-rekey] $*" >&2; exit 1; }

            # Everything below that we create is private to the invoking user
            umask 077

            # Respect AGENIX_RULES / RULES if set. Otherwise find the rules file in the
            # nearest checkout above the current directory, then in the configured one
            if [ -z "''${AGENIX_RULES:-}" ] && [ -z "''${RULES:-}" ]; then
              dir=$PWD
              while [ ! -f "$dir/$rules_rel" ] && [ "$dir" != / ]; do
                dir=$(dirname -- "$dir")
              done
              [ -f "$dir/$rules_rel" ] || dir=$flake_dir
              [ -f "$dir/$rules_rel" ] || die "no $rules_rel above $PWD or in $flake_dir"
              export AGENIX_RULES="$dir/$rules_rel"
              log "rules: $AGENIX_RULES"
            fi

            stage=""
            # shellcheck disable=SC2317,SC2329  # only ever called through the traps below
            cleanup() {
              if [ -n "$stage" ]; then rm -rf -- "$stage"; fi
              ${agenix-usb}/bin/agenix-usb close
            }
            trap cleanup EXIT
            trap 'exit 130' INT
            trap 'exit 143' TERM
            trap 'exit 129' HUP

            # Asks for the LUKS passphrase
      			# Never fails by design, so check the result
            ${agenix-usb}/bin/agenix-usb open
            ${sudo} test -r "$key_file" \
              || die "master key not available ($key_file): is the stick plugged in and was it unlocked?"

            # The key is root-only on the stick, but agenix runs as you, and it reads the
            # identity once per secret so a pipe or fd won't do. Stage a copy on tmpfs
            runtime=''${XDG_RUNTIME_DIR:-/dev/shm}
            [ -d "$runtime" ] || die "$runtime is not a directory, need a tmpfs to stage the master key"
            stage=$(mktemp -d -p "$runtime" agenix-rekey.XXXXXX)
            # The redirect is meant to run as you: it writes into your own tmpfs dir
            # shellcheck disable=SC2024
            ${sudo} cat -- "$key_file" > "$stage/identity"
            [ -s "$stage/identity" ] || die "$key_file is empty"

            log "rekeying every secret with the master key"
            status=0
            ${agenixBin} --rekey --identity "$stage/identity" "$@" || status=$?
            if [ "$status" -eq 0 ]; then
              log "done"
            else
              log "agenix failed (exit $status), earlier secrets may already be rekeyed: check git status"
            fi
            exit "$status"
    '';
  };

  agenix-rekey-smart = pkgs.writeShellApplication {
    name = "agenix-rekey-smart";
    runtimeInputs = [
      pkgs.age
      pkgs.coreutils
      pkgs.findutils
      pkgs.nix
    ];
    text = ''
      set -euo pipefail

      log() { echo "[smart-rekey] $*"; }

      # Build agenix- and age-compatible argv arrays once
      # age's -i (and agenix's --identity) take exactly one value per flag,
      # so a repeat is mandatory for more than one identity
      id_args_age=()   # for age -d
      id_args_agenix=() # for agenix --rekey
      for id in /etc/age/chaos.key /etc/age/root.key; do
        if [ -r "$id" ]; then
          id_args_age+=(-i "$id")
          id_args_agenix+=(--identity "$id")
        fi
      done

      if [ ''${#id_args_age[@]} -eq 0 ]; then
        log "no host identities readable (/etc/age/{chaos,root}.key); nothing to do"
        exit 1
      fi

      # Locate the rules file identically to agenix-rekey-usb
      rules_rel=${lib.escapeShellArg rulesRel}
      flake_dir=${lib.escapeShellArg cfg.flakeDir}
      if [ -z "''${AGENIX_RULES:-}" ] && [ -z "''${RULES:-}" ]; then
        dir=$PWD
        while [ ! -f "$dir/$rules_rel" ] && [ "$dir" != / ]; do
          dir=$(dirname -- "$dir")
        done
        [ -f "$dir/$rules_rel" ] || dir=$flake_dir
        [ -f "$dir/$rules_rel" ] || { log "no $rules_rel found"; exit 1; }
        export AGENIX_RULES="$dir/$rules_rel"
      fi
      log "rules: $AGENIX_RULES"

      secrets_dir=$(dirname "$AGENIX_RULES")
      rekeyed=0
      skipped=0

      for f in "$secrets_dir"/*.age; do
        [ -e "$f" ] || continue
        base=$(basename "$f")

        # ONE -i per identity, not "-i id1 id2"
        if ! ${pkgs.age}/bin/age -d "''${id_args_age[@]}" "$f" >/dev/null 2>&1; then
          log "skip $base (not decryptable with host identities)"
          skipped=$((skipped + 1))
          continue
        fi

        # Pull the recipients list out of the rules
        recipients=$(nix eval --raw --impure --expr "
          let r = import $AGENIX_RULES;
          in builtins.concatStringsSep \" \" r.\"$base\".publicKeys
        ")

        # ONE -r per recipient (age -r does not take a list)
        rec_args=()
        for r in $recipients; do
          rec_args+=(-r "$r")
        done

        tmp=$(mktemp -p "''${XDG_RUNTIME_DIR:-/dev/shm}" rekey.XXXXXX)
        trap 'rm -f -- "$tmp"' RETURN

        ${pkgs.age}/bin/age -d "''${id_args_age[@]}" "$f" > "$tmp"
        ${pkgs.age}/bin/age "''${rec_args[@]}" -o "$f.new" "$tmp"
        mv -- "$f.new" "$f"
        rm -f -- "$tmp"
        trap - RETURN

        log "rekeyed $base"
        rekeyed=$((rekeyed + 1))
      done

      log "done: rekeyed=$rekeyed skipped=$skipped"
    '';
  };

  # agenix itself, with rekey/-r/--rekey as the first argument routed to the script above
  # Everything else goes straight through to the real agenix
  agenix-wrapped = pkgs.writeShellApplication {
    name = "agenix";
    text = ''
      case "''${1:-}" in
        rekey | -r | --rekey)
          shift
          if ${pkgs.coreutils}/bin/test -b "/dev/disk/by-uuid/${usbUuid}"; then
            exec ${agenix-rekey-usb}/bin/agenix-rekey-usb "$@"
          else
            exec ${agenix-rekey-smart}/bin/agenix-rekey-smart "$@"
          fi
          ;;
        *) exec ${agenixBin} "$@" ;;
      esac
    '';
  };
in
{
  options.age.smartRekey.flakeDir = lib.mkOption {
    type = lib.types.str;
    default = "/etc/nixos";
    description = ''
      Where this flake is checked out. `agenix rekey` looks for the rules file
      upwards from the current directory first and only falls back to this when
      run from somewhere else.
    '';
  };

  config = {
    assertions = [
      {
        assertion = builtins.pathExists rulesFile;
        message = "common-age.nix: rulesFile (${toString rulesFile}) does not exist, it must sit next to the .age files";
      }
    ];

    environment.systemPackages = [
      agenix-usb
      agenix-rekey-usb
      agenix-rekey-smart
      agenix-wrapped
    ];

    # Mount point for agenix-usb (nothing is mounted here automatically)
    systemd.tmpfiles.rules = [ "d ${mountPoint} 0700 root root -" ];

    age = {
      # Lists from different modules are concatenated in module order
      # mkBefore pins the USB key to the front wherever the other entries come from
      identityPaths = lib.mkMerge [
        (lib.mkBefore [ keyFile ])
        [
          "/etc/age/chaos.key"
          "/etc/age/root.key"
        ]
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
  };
}
