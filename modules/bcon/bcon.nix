{
  lib,
  rustPlatform,
  fetchFromGitHub,
  pkg-config,
  cmake,
  mesa,
  libGL,
  libdrm,
  libinput,
  libxkbcommon,
  seatd,
  wayland,
  dbus,
  systemd,
  fontconfig,
  freetype,
  libgbm,
  libglvnd,
  bconSrc ? null,
}:

rustPlatform.buildRustPackage rec {
  pname = "bcon";
  version = "1.10.0";

  src =
    if bconSrc != null then
      bconSrc
    else
      fetchFromGitHub {
        owner = "sanohiro";
        repo = "bcon";
        rev = "v${version}";
        hash = "sha256-8Nge6rIqXaxb5nY7MroJ9h6woLGggFYxjk4R6cAq7tk=";
      };

  cargoLock = {
    lockFile = "${src}/Cargo.lock";
    # Let nix fetch and git create deps in lockfile without having to add hashes for each
    allowBuiltinFetchGit = true;
  };

  patches = [
    ./bcon-kitty-placeholders.patch
    ./bcon-kitty-c1-anchored.patch
    ./bcon-handoff.patch
  ];

  postPatch = ''
    find . -type f -name '*.rs' -exec sed -i 's|"/bin/login"|"/run/current-system/sw/bin/login"|g' {} +
    grep -q '/run/current-system/sw/bin/login' src/terminal/pty.rs \
      || { echo "bcon patch: login path not found in src/terminal/pty.rs" >&2; exit 1; }

    # Shape ligatures in bold text too. Multi-codepoint clusters (combining marks,
    # variation selectors) keep using the regular-only cluster path, so bold
    # text with those still gets bold glyphs.
    sed -z -E -i 's/(let mut shaped_drawn = false;[[:space:]]*if matches!\(font_style, )font::lcd_atlas::FontStyle::Regular\)([[:space:]]*\{[[:space:]]*if grapheme\.len\(\) > first_char\.len_utf8\(\))/\1font::lcd_atlas::FontStyle::Regular | font::lcd_atlas::FontStyle::Bold)\2 \&\& matches!(font_style, font::lcd_atlas::FontStyle::Regular)/' src/main.rs
    grep -q 'FontStyle::Regular | font::lcd_atlas::FontStyle::Bold' src/main.rs \
      || { echo "bcon patch: ligature style gate not found in src/main.rs" >&2; exit 1; }
  '';

  nativeBuildInputs = [
    pkg-config
    cmake
    rustPlatform.bindgenHook
  ];

  buildInputs = [
    mesa
    libGL
    libdrm
    libinput
    libxkbcommon
    seatd
    wayland
    dbus
    systemd # libudev
    fontconfig
    freetype
    libgbm
    libglvnd
  ];

  NIX_LDFLAGS = [
    "--push-state"
    "--no-as-needed"
    "-lEGL"
    "-lGLESv2"
    "--pop-state"
  ];

  # bcons tests check real DRM/GPU/TTY which arent allowed in the nix sandbox
  doCheck = false;

  meta = {
    description = "GPU-accelerated terminal emulator for the Linux console (TTY), no X11/Wayland required";
    homepage = "https://github.com/sanohiro/bcon";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "bcon";
  };
}
