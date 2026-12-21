#!/bin/sh
# The app is called Daedalus; its bundle id stays dev.altitude.Altitude, which macOS ties permissions and settings to.
# Builds dist/Daedalus.app (universal arm64+x86_64 when vendor libs allow), a .zip and a .dmg,
# then installs the app to ~/Applications.
#   UNIVERSAL=0 scripts/build-app.sh   # native arch only (faster)
#   INSTALL=0   scripts/build-app.sh   # skip installing
#   QUICK=1     scripts/build-app.sh   # this Mac only, no .zip or .dmg, and only what changed is compiled (a slower
#                                      debug build): for trying a change. Finish with a full build.
set -eu
CONFIG=release; [ "${QUICK:-0}" = 1 ] && UNIVERSAL=0 && CONFIG=debug
ROOT=$(cd "$(dirname "$0")/.." && pwd); cd "$ROOT"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
VERSION="${VERSION:-1.1.1}"
DIST="$ROOT/dist"; APP="$DIST/Daedalus.app"

# Universal only if every static lib carries both slices (scripts/bootstrap.sh builds them).
ARCHS="--arch arm64"
if [ "${UNIVERSAL:-1}" = 1 ] && lipo -info vendor/whisper/lib/libwhisper.a | grep -q x86_64; then ARCHS="--arch arm64 --arch x86_64"; fi
[ $CONFIG = debug ] && ARCHS=""
swift build -c $CONFIG $ARCHS --product AltitudeApp
BIN=$(swift build -c $CONFIG $ARCHS --show-bin-path)

rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN/AltitudeApp" "$APP/Contents/MacOS/Daedalus"
cp vendor/sherpa/lib/libsherpa-onnx-c-api.dylib vendor/sherpa/lib/libonnxruntime.dylib "$APP/Contents/Frameworks/"
for b in "$APP/Contents/MacOS/Daedalus"; do
  # Drop the build machine's vendor rpath so the bundle only loads its own Frameworks.
  install_name_tool -delete_rpath "$ROOT/vendor/sherpa/lib" "$b" 2>/dev/null || true
done

# Icon, rendered from the same code as the in-app logo.
ICON="$APP/Contents/Resources/Daedalus.icns"
if [ $CONFIG = debug ] && [ -f "$HOME/Applications/Daedalus.app/Contents/Resources/Daedalus.icns" ]; then cp "$HOME/Applications/Daedalus.app/Contents/Resources/Daedalus.icns" "$ICON"; else
ICONSET="$DIST/Daedalus.iconset"; rm -rf "$ICONSET"; mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  "$BIN/AltitudeApp" --render-logo "$ICONSET/icon_${s}x${s}.png" $s
  "$BIN/AltitudeApp" --render-logo "$ICONSET/icon_${s}x${s}@2x.png" $((s * 2))
done
iconutil -c icns "$ICONSET" -o "$ICON"; rm -rf "$ICONSET"
fi

# The English speech model (57 MB) ships inside the app, so voice works offline on first use.
STT="vendor/models/ggml-base.en-q5_1.bin"
[ -f "$STT" ] || { mkdir -p vendor/models; curl -fL --retry 3 -o "$STT" https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en-q5_1.bin; }
cp "$STT" "$APP/Contents/Resources/"

cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Daedalus</string>
  <key>CFBundleDisplayName</key><string>Daedalus</string>
  <key>CFBundleIdentifier</key><string>dev.altitude.Altitude</string>
  <key>CFBundleExecutable</key><string>Daedalus</string>
  <key>CFBundleIconFile</key><string>Daedalus</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.productivity</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Daedalus listens when you choose Voice so you can talk to it. Speech is transcribed on this Mac.</string>
  <key>NSContactsUsageDescription</key><string>Daedalus reads contact names to recognize them accurately when you speak.</string>
  <key>NSBluetoothAlwaysUsageDescription</key><string>Daedalus turns Bluetooth on or off when you ask it to.</string>
  <key>NSAppleEventsUsageDescription</key><string>Daedalus opens and controls apps when you ask it to.</string>
  <key>NSHumanReadableCopyright</key><string>Altitude contributors. Apache-2.0.</string>
</dict></plist>
EOF

# Releases are signed with one self-signed "Altitude Release" certificate (no personal details in it) when this Mac
# has it, so macOS keeps Screen Recording / Accessibility grants across updates. Ad-hoc signatures change with every
# build, and then the switches in System Settings stay on but no longer apply.
REL="${RELEASE_IDENTITY:-$(security find-identity -p codesigning | awk -F'"' '/"Altitude Release"/ {print $2; exit}')}"
# Otherwise this Mac's own developer certificate, by its hash (its name holds an email address).
[ -n "$REL" ] || REL=$(security find-identity -v -p codesigning | awk '/Apple Development/ {print $2; exit}')
codesign --force --sign "${REL:--}" "$APP/Contents/Frameworks/"*.dylib
codesign --force --sign "${REL:--}" --identifier dev.altitude.Altitude "$APP"
echo "release signed with: ${REL:-ad-hoc}"
codesign --verify --deep --strict "$APP"

if [ "${QUICK:-0}" != 1 ]; then
rm -f "$DIST/Daedalus.zip" "$DIST/Daedalus.dmg"
ditto -c -k --keepParent "$APP" "$DIST/Daedalus.zip"
STAGE="$DIST/dmg"; rm -rf "$STAGE"; mkdir -p "$STAGE"; cp -R "$APP" "$STAGE/"; ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname Daedalus -srcfolder "$STAGE" -ov -format UDZO "$DIST/Daedalus.dmg"; rm -rf "$STAGE"
fi

if [ "${INSTALL:-1}" = 1 ]; then
  mkdir -p "$HOME/Applications"
  rm -rf "$HOME/Applications/Daedalus.app"; cp -R "$APP" "$HOME/Applications/"
  # The installed copy is signed like the releases ("Altitude Release"), so local builds and downloaded releases are
  # the same app to macOS and Screen Recording / Accessibility grants survive every rebuild and update.
  ID="${SIGN_IDENTITY:-$REL}"
  if [ -n "$ID" ]; then
    I="$HOME/Applications/Daedalus.app"
    codesign --force --sign "$ID" "$I/Contents/Frameworks/"*.dylib
    codesign --force --sign "$ID" --identifier dev.altitude.Altitude "$I"
    echo "installed copy signed with: $ID"
  fi
  echo "installed: ~/Applications/Daedalus.app"
fi
lipo -info "$APP/Contents/MacOS/Daedalus"
du -sh "$DIST"/Daedalus.*
