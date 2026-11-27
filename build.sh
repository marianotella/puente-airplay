#!/bin/zsh
# Compila Puente AirPlay sin Xcode (solo Command Line Tools).
#   ./build.sh           → build/PuenteAirPlay.app
#   ./build.sh install   → además la instala en ~/Applications y la abre
set -euo pipefail
cd "$(dirname "$0")"
APP=build/PuenteAirPlay.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O -swift-version 5 -target arm64-apple-macos14.2 \
  -framework AppKit -framework AVFoundation -framework AVKit -framework CoreAudio \
  -framework Network -framework ServiceManagement \
  Sources/main.swift -o "$APP/Contents/MacOS/PuenteAirPlay"

# Audio de prueba para la fuente 1 (solo modo --debug).
if [[ ! -f build/prueba.m4a ]]; then
  say -o build/prueba.m4a --file-format=m4af --data-format=aac \
    "Prueba de AirPlay. Si escuchás esto en el HomePod y el resto de la Mac sigue sonando en los parlantes, funciona."
fi
cp build/prueba.m4a "$APP/Contents/Resources/prueba.m4a"

# Firma ad-hoc con requisito por identificador: así el permiso de captura de audio
# no depende del hash del binario y (en lo posible) sobrevive a las recompilaciones.
codesign --force -s - -r='designated => identifier "local.puente-airplay"' "$APP"
echo "OK: $APP"

if [[ "${1:-}" == "install" ]]; then
  DEST="$HOME/Applications/PuenteAirPlay.app"
  pkill -x PuenteAirPlay 2>/dev/null && sleep 1 || true
  mkdir -p "$HOME/Applications"
  rm -rf "$DEST"
  cp -R "$APP" "$DEST"
  open "$DEST"
  echo "Instalada: $DEST"
fi
