{
  lib,
  stdenv,
  fetchFromCodeberg,
  pkg-config,
  python3,
  gettext,
  makeWrapper,
  cargo,
  rustc,
  rustPlatform,
  llvmPackages,

  sdl3,
  freetype,
  libxml2,
  luajit,
  physfs,
  openal,
  opus,
  dav1d,

  cmark,
  enet,
  glpk,
  libunibreak,
  suitesparse,

  openssl,
  libgit2,

  wayland,
  libxkbcommon,

  libGL,
  libglvnd,
  vulkan-loader,
  libdecor,
  dbus,
  udev,
  pipewire,
  alsa-lib,
  libpulseaudio,
  libx11,
  libxcursor,
  libxext,
  libxfixes,
  libxi,
  libxrandr,
  libxrender,

  libgbm,
  mesa,
  addDriverRunpath,

  naevSrc ? null,
  scalefactorPatch ? false,
  naevVendor ? "auto",
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "naev";
  version = "0.14.0";

  src =
    if naevSrc != null then
      naevSrc
    else
      fetchFromCodeberg {
        owner = "naev";
        repo = "naev";
        rev = "v${finalAttrs.version}";
        hash = "sha256-g5J1rPJW//lZV2+VeS7xnD4AxeFq8zqzrFqqUle6rB8=";
        fetchSubmodules = true;
        fetchLFS = true;
      };

  cargoDeps = rustPlatform.importCargoLock {
    lockFile = "${finalAttrs.src}/Cargo.lock";
    outputHashes = {
      "gltf-1.4.1" = "sha256-nSlREMX9EKNpBFAXMA9PUj2FeLEr9Yh8UayEzrJIUBQ=";
    };
  };

  CARGO_NET_OFFLINE = "true";
  OPENSSL_NO_VENDOR = "1";
  LIBGIT2_NO_VENDOR = "1";
  LIBGIT2_SYS_USE_PKG_CONFIG = "1";
  NAEV_VENDOR = naevVendor;

  nativeBuildInputs = [
    rustPlatform.cargoSetupHook
    rustPlatform.bindgenHook
    cargo
    rustc
    llvmPackages.clang
    pkg-config
    gettext
    makeWrapper
    (python3.withPackages (ps: [ ps.pyyaml ]))
  ];

  buildInputs = [
    sdl3
    freetype
    libxml2
    luajit
    physfs
    openal
    opus
    dav1d
    cmark
    enet
    glpk
    libunibreak
    suitesparse
    openssl
    libgit2
    wayland
    libxkbcommon
  ];

  postPatch = ''
    patchShebangs .

    echo "${finalAttrs.version}" > dat/VERSION

    substituteInPlace naevc/src/array.rs \
      --replace-fail 'use std::ffi::{CString, c_void};' \
                     'use std::ffi::{CString, c_char, c_void};' \
      --replace-fail '*mut i8' '*mut c_char' \
      --replace-fail '*const i8' '*const c_char'
  ''
  + lib.optionalString scalefactorPatch ''
    sed -i '/window_addFader/ {
      :loop
      /)[[:space:]]*;/! {
        N
        b loop
      }
      /conf\.scalefactor/ {
        s/log[[:space:]]*([[:space:]]*1\.[[:space:]]*)/log( 0.1 )/g
        s/log[[:space:]]*([[:space:]]*3\.[[:space:]]*)/log( 5.0 )/g
      }
    }' src/options.c
  '';

  buildPhase = ''
    runHook preBuild
    cargo xtask data
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    cargo xtask install --release --prefix "$out"
    runHook postInstall
  '';

  postFixup = ''
    wrapProgram "$out/bin/naev" \
      --set SDL_OPENGL_FORCE_SRGB_FRAMEBUFFER skip \
      --prefix LD_LIBRARY_PATH : "${addDriverRunpath.driverLink}/lib:${
        lib.makeLibraryPath [
          libgbm
          mesa
          libGL
          libglvnd
          vulkan-loader
          libdecor
          wayland
          libxkbcommon
          libx11
          libxcursor
          libxext
          libxfixes
          libxi
          libxrandr
          libxrender
          dbus
          udev
          pipewire
          alsa-lib
          libpulseaudio
        ]
      }"
  '';

  meta = {
    description = "2D action/rpg space game";
    mainProgram = "naev";
    homepage = "https://www.naev.org";
    license = lib.licenses.gpl3Plus;
    maintainers = with lib.maintainers; [ ralismark ];
    platforms = lib.platforms.linux;
  };
})
