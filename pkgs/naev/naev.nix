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
  softwareCursor ? false,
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
  + lib.optionalString softwareCursor ''
    # 1. Add SDL3 include to render.c
    substituteInPlace src/render.c \
      --replace-fail '#include "render.h"' \
                     '#include "render.h"
#include <SDL3/SDL.h>' \
      --replace-fail '#include "hook.h"' \
                     '#include "hook.h"
#include "input.h"'

    # 2. Insert software cursor draw call right before the gl_checkErr()
    #    at the end of render_all(). Anchor on the unique comment text.
    substituteInPlace src/render.c \
      --replace-fail '/* check error every loop */' \
                     'render_softwareCursor();

   /* check error every loop */'

    # 3. Replace render_exit's body with a call to the cleanup function
    substituteInPlace src/render.c \
      --replace-fail 'void render_exit( void )
{
   for ( int i = 0; i < PP_LAYER_MAX; i++ ) {' \
                     'void render_exit( void )
{
   render_softwareCursorExit();

   for ( int i = 0; i < PP_LAYER_MAX; i++ ) {'

    # 4. Declare the new functions in the header
    substituteInPlace src/render.h \
      --replace-fail 'void render_exit( void );' \
                     'void render_exit( void );
void render_softwareCursor( void );
void render_softwareCursorExit( void );'

    # 5. Insert software cursor draw before swap in naev.c (loading screen)
    substituteInPlace src/naev.c \
      --replace-fail '/* Flip buffers. HACK: Also try to catch a late-breaking resize from the WM' \
                     'render_softwareCursor();

   /* Flip buffers. HACK: Also try to catch a late-breaking resize from the WM'

    # 6. Append the implementation + cleanup function at end of render.c.
    #    IMPORTANT: NAEV_CURSOR_EOF must be at column 0 after Nix dedents.
    #    Put the terminator flush-left in this file (or use <<- instead of <<).
    cat >> src/render.c <<NAEV_CURSOR_EOF

/*
 * Software cursor.
 *
 * SDL's KMSDRM backend draws the mouse through a DRM cursor plane and has no
 * fallback when the driver lacks one, so the pointer is invisible there. Draw
 * it ourselves as the very last thing in the frame instead.
 *
 * NAEV_SOFTWARE_CURSOR: unset autodetects KMSDRM, 0 disables, 1 forces it on.
 * NAEV_SOFTWARE_CURSOR_SCALE: cursor size multiplier (default 2).
 * NAEV_SOFTWARE_CURSOR_NOHIDE: 1 ignores the idle auto-hide.
 */
#define SWCURSOR_W 12
#define SWCURSOR_H 19
/* 'X' white, 'o' black outline, '.' transparent. Hotspot is the top-left tip. */
static const char *swcursor_art[SWCURSOR_H] = {
   "oo..........",
   "oXo.........",
   "oXXo........",
   "oXXXo.......",
   "oXXXXo......",
   "oXXXXXo.....",
   "oXXXXXXo....",
   "oXXXXXXXo...",
   "oXXXXXXXXo..",
   "oXXXXXXXXXo.",
   "oXXXXXXXXXXo",
   "oXXXXXoooooo",
   "oXXoXXo.....",
   "oXo.oXXo....",
   "oo..oXXo....",
   "o....oXXo...",
   ".....oXXo...",
   "......oXXo..",
   "......oooo..",
};
static glTexture *swcursor_tex    = NULL;
static int        swcursor_mode   = -1; /**< -1 undecided, 0 off, 1 on. */
static double     swcursor_scale  = 2.;
static int        swcursor_nohide = 0;

/**
 * @brief Decides whether to draw a software cursor.
 */
static void render_softwareCursorInit( void )
{
   const char *env = SDL_getenv( "NAEV_SOFTWARE_CURSOR" );
   const char *drv = SDL_GetCurrentVideoDriver();

   if ( ( env == NULL ) || ( env[0] == '\0' ) )
      swcursor_mode = ( drv != NULL ) && ( SDL_strcmp( drv, "kmsdrm" ) == 0 );
   else
      swcursor_mode = !( ( SDL_strcmp( env, "0" ) == 0 ) ||
                         ( SDL_strcasecmp( env, "off" ) == 0 ) ||
                         ( SDL_strcasecmp( env, "false" ) == 0 ) );

   env = SDL_getenv( "NAEV_SOFTWARE_CURSOR_SCALE" );
   if ( env != NULL ) {
      double s = SDL_atof( env );
      if ( s > 0. )
         swcursor_scale = s;
   }
   env             = SDL_getenv( "NAEV_SOFTWARE_CURSOR_NOHIDE" );
   swcursor_nohide = ( env != NULL ) && ( SDL_strcmp( env, "1" ) == 0 );
}

/**
 * @brief Uploads the built-in cursor image.
 */
static glTexture *render_softwareCursorTex( void )
{
   float data[SWCURSOR_W * SWCURSOR_H * 4];
   for ( int y = 0; y < SWCURSOR_H; y++ ) {
      for ( int x = 0; x < SWCURSOR_W; x++ ) {
         char   c = swcursor_art[y][x];
         float *p = &data[4 * ( y * SWCURSOR_W + x )];
         p[0] = p[1] = p[2] = ( c == 'X' ) ? 1. : 0.;
         p[3]               = ( c == '.' ) ? 0. : 1.;
      }
   }
   return gl_loadImageData( data, SWCURSOR_W, SWCURSOR_H, 1, 1,
                            "softwarecursor", 0 );
}

/**
 * @brief Draws the software cursor on top of everything else.
 */
void render_softwareCursor( void )
{
   if ( swcursor_mode < 0 )
      render_softwareCursorInit();
   if ( !swcursor_mode )
      return;
   /* Respect the idle auto-hide unless asked not to. */
   if ( !swcursor_nohide && !input_mouseIsShown() )
      return;

   if ( swcursor_tex == NULL ) {
      swcursor_tex = render_softwareCursorTex();
      if ( swcursor_tex == NULL ) { /* Don't retry every frame. */
         swcursor_mode = 0;
         return;
      }
   }

   float wx, wy, sx, sy;
   SDL_GetMouseState( &wx, &wy );
   gl_windowToScreenPos( &sx, &sy, wx, wy );

   /* Don't trust whatever the last pass (or a Lua shader) left behind. */
   glBindFramebuffer( GL_FRAMEBUFFER, 0 );
   glViewport( 0, 0, gl_screen.rw, gl_screen.rh );
   gl_defViewport();
   gl_unclipRect();
   glDisable( GL_DEPTH_TEST );
   glEnable( GL_BLEND );
   glBlendEquation( GL_FUNC_ADD );
   glBlendFuncSeparate( GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA, GL_ONE,
                        GL_ONE_MINUS_SRC_ALPHA );

   /* Screen coordinates have their origin at the bottom left. */
   const double w = SWCURSOR_W * swcursor_scale;
   const double h = SWCURSOR_H * swcursor_scale;
   gl_renderScale( swcursor_tex, (double)sx, (double)sy - h, w, h, NULL );
}

/**
 * @brief Frees the software cursor texture.
 */
void render_softwareCursorExit( void )
{
   if ( swcursor_tex != NULL ) {
      gl_freeTexture( swcursor_tex );
      swcursor_tex = NULL;
   }
   swcursor_mode = -1;
}
NAEV_CURSOR_EOF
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
      --set SDL_KMSDRM_ATOMIC 0 \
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
