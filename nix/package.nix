{
  lib,
  stdenvNoCC,
  python3,
  wrapGAppsHook3,
  gobject-introspection,
  gtk3,
  gtk-layer-shell,
}:
let
  python = python3.withPackages (ps: [
    ps.pygobject3
    ps.pycairo
  ]);
in
stdenvNoCC.mkDerivation {
  pname = "hypr-column-frames";
  version = "0.1.0";

  src = ../column-frames.py;
  dontUnpack = true;

  nativeBuildInputs = [
    wrapGAppsHook3
    gobject-introspection
  ];
  buildInputs = [
    gtk3
    gtk-layer-shell
  ];

  installPhase = ''
    runHook preInstall
    install -Dm755 $src $out/bin/hypr-column-frames
    substituteInPlace $out/bin/hypr-column-frames \
      --replace-fail "#!/usr/bin/env python3" "#!${python}/bin/python3"
    runHook postInstall
  '';

  meta = {
    description = "Overlay that draws frames around the columns of the scrolling++ Hyprland layout";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "hypr-column-frames";
  };
}
