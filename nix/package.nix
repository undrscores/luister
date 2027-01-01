# luister as a Nix package. `commit` is what `luister --version` says it was made from.
{
  lib,
  stdenv,
  zig,
  pkg-config,
  wayland-scanner,
  alsa-lib,
  dbus,
  ffmpeg-headless,
  fontconfig,
  freetype,
  libpulseaudio,
  libxkbcommon,
  wayland,
  wayland-protocols,
  commit ? null,
}:
let
  version = "0.1.0";
  flags = [
    "-Dcpu=baseline"
    "--release=safe"
    "-Dversion=${version}"
  ]
  ++ lib.optional (commit != null) "-Dcommit=${commit}";
in
stdenv.mkDerivation {
  pname = "luister";
  inherit version;

  # (Only what it is made of: a change in the docs is no reason to build again.)
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../data
      ../src
      ../vendor
    ];
  };

  nativeBuildInputs = [
    pkg-config
    wayland-scanner
    zig.hook
  ];
  buildInputs = [
    alsa-lib
    dbus
    ffmpeg-headless # (PipeWire brings it too)
    fontconfig
    freetype
    libpulseaudio # PipeWire answers to this
    libxkbcommon
    wayland
    wayland-protocols
  ];

  dontSetZigDefaultFlags = true;
  zigBuildFlags = flags;
  zigCheckFlags = flags;
  doCheck = true;

  postInstall = ''
    install -Dm644 data/luister.desktop $out/share/applications/luister.desktop
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/luister --version
    runHook postInstallCheck
  '';

  meta = {
    description = "Small music player, in the terminal or a window";
    homepage = "https://github.com/undrscores/luister";
    license = lib.licenses.mit;
    mainProgram = "luister";
    platforms = lib.platforms.linux;
  };
}
