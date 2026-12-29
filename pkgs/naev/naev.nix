{
  lib,
  stdenv,
  fetchFromCodeberg,
  fetchFromGitHub,
  fetchurl,
  unzip,
  pkg-config,
  python3,
  sdl3,
  dav1d,
  opus,
  libgit2,
  libssh2,
  libzip,
  enet,
  freetype,
  glpk,
  intltool,
  libpng,
  libunibreak,
  libvorbis,
  libxml2,
  luajit,
  meson,
  ninja,
  openal,
  openblas,
  pcre2,
  physfs,
  suitesparse,
  libyaml,
  cmark,
  dbus,
  rustPlatform,
  cargo,
  rustc,
  llvmPackages,
  rust-bindgen,
  openssl,
  naevSrc ? null,
  scalefactorPatch ? false,
}:

let
  lyaml = fetchFromGitHub {
    owner = "gvvaughan";
    repo = "lyaml";
    tag = "v6.2.8";
    hash = "sha256-ADLXi38sAs9ifQ4HJoYzgdp/dw0axGmVCtqJjpqWcmQ=";
  };
  nativefiledialog-extended = fetchFromGitHub {
    owner = "btzy";
    repo = "nativefiledialog-extended";
    tag = "v1.2.1";
    hash = "sha256-GwT42lMZAAKSJpUJE6MYOpSLKUD5o9nSe9lcsoeXgJY=";
  };
  nativefiledialog-extended-patch = fetchurl {
    url = "https://wrapdb.mesonbuild.com/v2/nativefiledialog-extended_1.2.1-1/get_patch";
    hash = "sha256-BEouiB2HTVWokrYc9VOqdnjRwPBs+us5obQ/NMqXawk=";
  };

  cargoDeps = rustPlatform.importCargoLock {
    lockFile = ./Cargo.lock;
    outputHashes = {
      "gltf-1.4.1" = "sha256-FL0QQSfLq7CjazE/R7P3AwCCCptHo4gtJYa3F0iG7Jc=";
      "image-0.25.9" = "sha256-mAlC+wi4lLW5oMbz36vT1/+7Xad4f//iwrHqiIsGLus=";
    };
  };
in
stdenv.mkDerivation (finalAttrs: {
  pname = "naev";
  version = "0.13.5";

  CARGO_NET_OFFLINE = "true";
  OPENSSL_NO_VENDOR = "1";
  LIBSSH2_SYS_USE_PKG_CONFIG = "1";
  LIBGIT2_NO_VENDOR = "1";
  LIBGIT2_SYS_USE_PKG_CONFIG = "1";

  cargoDeps = cargoDeps;

  src =
    if naevSrc != null then
      naevSrc
    else
      fetchFromCodeberg {
        owner = "naev";
        repo = "naev";
        rev = "v${finalAttrs.version}";
        hash = "sha256-kmY50iqGLuaN+ta4xqYr9YnfuouXDbypriNBm5WMtik=";
        fetchSubmodules = true;
        fetchLFS = true;
      };

  buildInputs = [
    sdl3
    dav1d
    opus
    libgit2
    libssh2
    libzip
    enet
    freetype
    glpk
    libpng
    libunibreak
    libvorbis
    libxml2
    luajit
    openal
    openblas
    pcre2
    physfs
    suitesparse
    libyaml
    cmark
    dbus
    openssl
  ];

  nativeBuildInputs = [
    rustPlatform.cargoSetupHook
    (python3.withPackages (
      ps: with ps; [
        pyyaml
        mutagen
      ]
    ))
    meson
    ninja
    pkg-config
    intltool
    unzip
    cargo
    rustc
    llvmPackages.clang
    rust-bindgen
  ];

  postUnpack = ''
    cp ${./Cargo.lock} ''${sourceRoot}/Cargo.lock
  '';

  mesonFlags = [
    "-Ddocs_c=disabled"
    "-Ddocs_lua=disabled"
    "-Dluajit=enabled"
  ];

  postPatch = ''
    patchShebangs .

    mkdir -p subprojects
    cp -r ${lyaml} subprojects/lyaml-6.2.8
    chmod -R +w subprojects/lyaml-6.2.8
    cp -r subprojects/packagefiles/lyaml/* subprojects/lyaml-6.2.8 2>/dev/null || true

    cp -r ${nativefiledialog-extended} subprojects/nativefiledialog-extended-1.2.1
    chmod -R +w subprojects/nativefiledialog-extended-1.2.1
    tmp=$(mktemp -d)
    unzip ${nativefiledialog-extended-patch} -d $tmp
    cp -r $tmp/*/* subprojects/nativefiledialog-extended-1.2.1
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

  postConfigure = ''
    # cargoSetupHook wrote its config in $NIX_BUILD_TOP (/build), because
    # postUnpack runs *before* stdenv cds into the source root.
    mkdir -p cargo-home
    cfg="$NIX_BUILD_TOP/.cargo/config.toml"
    [ -f "$cfg" ] || cfg="$NIX_BUILD_TOP/$sourceRoot/.cargo/config.toml"
    cp "$cfg" cargo-home/config.toml

    # Meson generates the workspace Cargo.toml in the build dir (cwd here).
    cp ${./Cargo.lock} Cargo.lock
  '';

  buildPhase = ''
    runHook preBuild

    # Pass 1: build the C libs and run cargo (produces the dependency rlibs).
    # The final naev link fails because cargo 1.100 no longer puts deps in
    # src/release/deps. Ignore that failure.
    TERM=dumb ninja -j"$NIX_BUILD_CORES" $ninjaFlags || true

    # cargo 1.100 scatters rlibs across build/<pkg>/<hash>/out dirs. Feed every
    # dir that actually contains an rlib/.so to the final rustc via the wrapper.
    export NIX_RUSTFLAGS="$(
      find "$PWD" \( -name '*.rlib' -o -name '*.so' \) -printf '-L dependency=%h\n' \
        | sort -u | tr '\n' ' '
    )"

    # Pass 2: cargo's fingerprint is unchanged, so nothing recompiles; only the
    # failed naev link re-runs, now able to find anyhow & co.
    TERM=dumb ninja -j"$NIX_BUILD_CORES" $ninjaFlags

    runHook postBuild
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
