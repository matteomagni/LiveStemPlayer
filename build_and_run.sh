#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
unset SDKROOT

OUT_DIR=".build/manual"
BIN_PATH="$OUT_DIR/LiveStemPlayer"
INFO_PLIST_PATH="$OUT_DIR/Info.plist"
SOURCES=(
  "Sources/LiveStemPlayer/Models.swift"
  "Sources/LiveStemPlayer/PerformanceDiagnostics.swift"
  "Sources/LiveStemPlayer/AudioChannel.swift"
  "Sources/LiveStemPlayer/SessionWAVWriter.swift"
  "Sources/LiveStemPlayer/SessionRecorder.swift"
  "Sources/LiveStemPlayer/LiveStemBackend.swift"
  "Sources/LiveStemPlayer/AUPluginCatalog.swift"
  "Sources/LiveStemPlayer/TransportClock.swift"
  "Sources/LiveStemPlayer/SessionRecordView.swift"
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

echo "Compilazione di LiveStemPlayer..."
swiftc -O \
  "${SOURCES[@]}" \
  -o "$BIN_PATH" \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$INFO_PLIST_PATH" \
  -framework CoreAudio \
  -framework CoreMIDI \
  -framework AudioToolbox \
  -framework CoreAudioKit \
  -framework SwiftUI \
  -framework AppKit

if [[ "${1:-}" == "--build-only" ]]; then
  echo "Build completata: $BIN_PATH"
  exit 0
fi

echo "Avvio di LiveStemPlayer..."
exec "$BIN_PATH"