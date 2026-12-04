#!/usr/bin/env bash
# Crea dist/LiveStemPlayer.app (build Release ottimizzata, firma ad-hoc).
#
#   ./build_app.sh            compila e crea il bundle
#   ./build_app.sh --open     compila, crea il bundle e lo apre
#
# Non sposta, non copia e non modifica le cartelle StemPacks.
# Se esiste ./StemPacks accanto a questo script e nell'app non e' ancora
# stata scelta una cartella, la imposta come cartella "Personalizzata",
# cosi' l'app usa i pack che hai gia' preparato ovunque tu la metta.
set -euo pipefail

cd "$(dirname "$0")"
REPO_DIR="$(pwd)"
unset SDKROOT

APP_NAME="LiveStemPlayer"
BUNDLE_ID="com.livestemplayer.app"   # stesso id della build attuale: preferenze condivise
VERSION="1.0"
BUILD_NUMBER="$(date +%Y%m%d%H%M)"

BUILD_DIR=".build/app"
APP_DIR="dist/$APP_NAME.app"
CONTENTS="$APP_DIR/Contents"

mkdir -p "$BUILD_DIR"

echo "==> Compilazione Release (ottimizzata, whole-module)..."
swiftc -O -whole-module-optimization \
  -module-name "$APP_NAME" \
  Sources/LiveStemPlayer/*.swift \
  -o "$BUILD_DIR/$APP_NAME" \
  -framework CoreAudio \
  -framework CoreMIDI \
  -framework AudioToolbox \
  -framework CoreAudioKit \
  -framework SwiftUI \
  -framework AppKit

echo "==> Creazione bundle $APP_DIR ..."
rm -rf "$APP_DIR"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
cp "$BUILD_DIR/$APP_NAME" "$CONTENTS/MacOS/$APP_NAME"

cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>it</string>
  <key>CFBundleExecutable</key>
  <string>$APP_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$BUNDLE_ID</string>
  <key>CFBundleName</key>
  <string>$APP_NAME</string>
  <key>CFBundleDisplayName</key>
  <string>LiveStemPlayer</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleShortVersionString</key>
  <string>$VERSION</string>
  <key>CFBundleVersion</key>
  <string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key>
  <string>10.15</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.music</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSAppSleepDisabled</key>
  <true/>
  <key>NSSupportsAutomaticTermination</key>
  <false/>
  <key>NSSupportsSuddenTermination</key>
  <false/>
</dict>
</plist>
EOF
printf 'APPL????' > "$CONTENTS/PkgInfo"

# Firma ad-hoc, senza hardened runtime: cosi' i plugin Audio Unit di terze
# parti continuano a caricarsi come nella build attuale.
echo "==> Firma ad-hoc..."
codesign --force --deep --sign - "$APP_DIR"
codesign --verify --verbose=1 "$APP_DIR"

# Cartella StemPacks: punta l'app ai pack gia' esistenti, senza toccarli.
PREF_KEY="LiveStemPlayer.customStemPacksDirectoryPath"
# Se la cartella scelta in passato non esiste piu' (es. StemPacks spostata),
# dimentica solo l'impostazione, cosi' l'app torna alla predefinita.
if SAVED="$(defaults read "$BUNDLE_ID" "$PREF_KEY" 2>/dev/null)" && [[ -n "$SAVED" ]] && [[ ! -d "$SAVED" ]]; then
  defaults delete "$BUNDLE_ID" "$PREF_KEY"
  echo "==> La cartella impostata prima ($SAVED) non esiste piu': torno alla predefinita."
fi
if [[ -d "$REPO_DIR/StemPacks" ]]; then
  if CURRENT="$(defaults read "$BUNDLE_ID" "$PREF_KEY" 2>/dev/null)" && [[ -n "$CURRENT" ]]; then
    echo "==> Cartella StemPacks gia' impostata nell'app: $CURRENT (non la cambio)"
  else
    defaults write "$BUNDLE_ID" "$PREF_KEY" -string "$REPO_DIR/StemPacks"
    echo "==> Cartella StemPacks impostata su: $REPO_DIR/StemPacks"
  fi
else
  MUSIC_PACKS="$HOME/Music/LiveStemPlayer/StemPacks"
  if [[ -d "$MUSIC_PACKS" ]]; then
    echo "==> Nessuna ./StemPacks qui: l'app usera' $MUSIC_PACKS ($(find "$MUSIC_PACKS" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ') pack)."
  else
    echo "==> Nessuna ./StemPacks qui: l'app creera' $MUSIC_PACKS al primo avvio (o usera' quella scelta in Settings)."
  fi
fi

echo
echo "Fatto: $REPO_DIR/$APP_DIR"
echo "Puoi aprirla da qui o trascinarla in /Applicazioni."

if [[ "${1:-}" == "--open" ]]; then
  open "$APP_DIR"
fi
