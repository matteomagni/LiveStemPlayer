#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
unset SDKROOT

OUT_DIR=".build/manual"
BIN_PATH="$OUT_DIR/LiveStemPlayer"
INFO_PLIST_PATH="$OUT_DIR/Info.plist"
SOURCES=(
  "Sources/LiveStemPlayer/Models.swift"
  "Sources/LiveStemPlayer/Setlists.swift"
  "Sources/LiveStemPlayer/PerformanceDiagnostics.swift"
  "Sources/LiveStemPlayer/AudioChannel.swift"
  "Sources/LiveStemPlayer/SessionFileWriters.swift"
  "Sources/LiveStemPlayer/OggConverter.swift"
  "Sources/LiveStemPlayer/SessionRecorder.swift"
  "Sources/LiveStemPlayer/StemSeparator.swift"
  "Sources/LiveStemPlayer/LiveStemBackend.swift"
  "Sources/LiveStemPlayer/AUPluginCatalog.swift"
  "Sources/LiveStemPlayer/TransportClock.swift"
  "Sources/LiveStemPlayer/SessionRecordView.swift"
  "Sources/LiveStemPlayer/StemSeparationView.swift"
  "Sources/LiveStemPlayer/Theme.swift"
  "Sources/LiveStemPlayer/EQCurve.swift"
  "Sources/LiveStemPlayer/HeaderViews.swift"
  "Sources/LiveStemPlayer/MixerViews.swift"
  "Sources/LiveStemPlayer/ChannelPanelView.swift"
  "Sources/LiveStemPlayer/SetlistViews.swift"
  "Sources/LiveStemPlayer/ContentView.swift"
  "Sources/LiveStemPlayer/main.swift"
)

mkdir -p "$OUT_DIR"

cat > "$INFO_PLIST_PATH" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>com.livestemplayer.app</string>
  <key>CFBundleName</key>
  <string>LiveStemPlayer</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSAppSleepDisabled</key>
  <true/>
</dict>
</plist>
EOF

# Encoder MP3 (LAME) e FLAC, decoder ogg (Vorbis e Opus) in C: ricompilati solo se cambiano i sorgenti.
CODEC_DIR="$OUT_DIR/codecs"
CODEC_STAMP="$CODEC_DIR/.done"
if [[ ! -f "$CODEC_STAMP" || -n "$(find Sources/CLame Sources/CFLAC Sources/COgg -type f -newer "$CODEC_STAMP" | head -1)" ]]; then
  echo "Compilazione dei codec MP3, FLAC e ogg..."
  rm -rf "$CODEC_DIR"
  mkdir -p "$CODEC_DIR"
  for lib in CLame CFLAC; do
    for src in "Sources/$lib/lib/"*.c; do
      clang -O2 -w -DHAVE_CONFIG_H -DFLAC__NO_DLL \
        -I "Sources/$lib/include" -I "Sources/$lib/lib" \
        -c "$src" -o "$CODEC_DIR/$lib-$(basename "$src" .c).o"
    done
  done
  # Ogg ha file con lo stesso nome in cartelle diverse: l'oggetto prende il percorso.
  while IFS= read -r src; do
    obj="${src#Sources/COgg/lib/}"
    clang -O2 -w -DHAVE_CONFIG_H \
      -I Sources/COgg/include -I Sources/COgg/lib -I Sources/COgg/lib/inc \
      -I Sources/COgg/lib/opus -I Sources/COgg/lib/opus/celt -I Sources/COgg/lib/opus/silk \
      -c "$src" -o "$CODEC_DIR/COgg-${obj//\//-}.o"
  done < <(find Sources/COgg/lib -name '*.c')
  touch "$CODEC_STAMP"
fi

echo "Compilazione di LiveStemPlayer..."
swiftc -O \
  -I Sources/CLame/include \
  -I Sources/CFLAC/include \
  -I Sources/COgg/include \
  "${SOURCES[@]}" \
  "$CODEC_DIR"/*.o \
  -o "$BIN_PATH" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$INFO_PLIST_PATH" \
  -framework CoreAudio \
  -framework CoreMIDI \
  -framework AudioToolbox \
  -framework CoreAudioKit \
  -framework SwiftUI \
  -framework AppKit

# Python, modello e script di "Separa in stem...". Se qualcosa manca (per
# esempio la rete) l'app funziona lo stesso, senza la separazione.
Tools/prepara_separazione.sh "$OUT_DIR/StemSeparation" ||
  echo "ATTENZIONE: \"Separa in stem...\" non sara' disponibile in questa build."

if [[ "${1:-}" == "--build-only" ]]; then
  echo "Build completata: $BIN_PATH"
  exit 0
fi

echo "Avvio di LiveStemPlayer..."
exec "$BIN_PATH"