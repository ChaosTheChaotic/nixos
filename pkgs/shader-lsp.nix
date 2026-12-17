{
  pkgs ? import <nixpkgs> { },
  lspSrc ? null,
}:

pkgs.rustPlatform.buildRustPackage rec {
  pname = "shader_language_server";
  version = "2.1.0";

  src =
    if lspSrc == null then
      pkgs.fetchCrate {
        inherit pname version;
        hash = "sha256-hiZplw6POmYUabaYAMOL5PZ6cutliwKiChuJmXaTUvk=";
      }
    else
      lspSrc;

  cargoHash = "sha256-z1SNKTiv/+SE4XMNsQ4lXLg/zawVzr4+S698So3jLGU=";

  doCheck = false;

  buildInputs = with pkgs; [
    glslang
    directx-shader-compiler
    llvmPackages.libclang
  ];

  nativeBuildInputs = with pkgs; [
    llvmPackages.clang
    pkg-config
    makeWrapper
  ];

  LIBCLANG_PATH = "${pkgs.llvmPackages.libclang.lib}/lib";

  postInstall = ''
    wrapProgram $out/bin/shader-language-server \
      --prefix LD_LIBRARY_PATH : "${
        pkgs.lib.makeLibraryPath [
          pkgs.glslang
          pkgs.directx-shader-compiler
        ]
      }"
  '';
}
