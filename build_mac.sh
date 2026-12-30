#!/usr/bin/env bash
set -euo pipefail

PROJ_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$PROJ_DIR/build_mac"
DIST_DIR="$PROJ_DIR/dist_mac"
mkdir -p "$BUILD_DIR" "$DIST_DIR"

MIN_MACOS="12.0"
APP_VERSION="${APP_VERSION:-1.1.6}"
APP_BUILD="${APP_BUILD:-116}"
COMMON_FLAGS=(
  -std=c++20
  -O3
  -flto=thin
  -ffast-math
  -fobjc-arc
  -fvisibility=hidden
  -Wall
  -Wextra
  -Wno-unused-parameter
  -mmacosx-version-min="$MIN_MACOS"
  -DCATCURSOR_VERSION_STR=\"${APP_VERSION}\"
  -DNDEBUG
)
FRAMEWORKS=(
  -framework Cocoa
  -framework CoreGraphics
  -framework QuartzCore
  -framework Metal
  -framework Carbon
  -framework ApplicationServices
)

echo "==> Generating macOS AppIcon.icns from assets/AppIcon.ico..."
ICONSET="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
BASE_PNG="$BUILD_DIR/icon_base.png"
sips -s format png "$PROJ_DIR/assets/AppIcon.ico" --out "$BASE_PNG" >/dev/null
for sz in 16 32 128 256; do
  sips -z "$sz" "$sz" "$BASE_PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$BASE_PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done
sips -z 512 512 "$BASE_PNG" --out "$ICONSET/icon_512x512.png" >/dev/null
iconutil -c icns "$ICONSET" -o "$BUILD_DIR/AppIcon.icns"

echo "==> Compiling Metal SDF shader (mac/cat_shader.metal -> cat.metallib)..."
rm -f "$BUILD_DIR/cat.air" "$BUILD_DIR/cat.metallib"
if xcrun -sdk macosx metal -std=macos-metal2.4 -O2 -Wall -Wextra \
     -mmacosx-version-min="$MIN_MACOS" \
     -c "$PROJ_DIR/mac/cat_shader.metal" -o "$BUILD_DIR/cat.air" && \
   xcrun -sdk macosx metallib "$BUILD_DIR/cat.air" -o "$BUILD_DIR/cat.metallib"; then
  echo "    Precompiled Metal library: $BUILD_DIR/cat.metallib"
else
  echo "    [WARN] Offline MetalToolchain unavailable; will bundle cat_shader.metal for runtime compilation."
fi

echo "==> Compiling Intel (x86_64) slice..."
clang++ "${COMMON_FLAGS[@]}" -arch x86_64 \
  "$PROJ_DIR/mac/main_mac.mm" \
  "${FRAMEWORKS[@]}" \
  -o "$BUILD_DIR/CatCursor_x86_64"
strip -x "$BUILD_DIR/CatCursor_x86_64"

echo "==> Compiling Apple Silicon (arm64) slice..."
clang++ "${COMMON_FLAGS[@]}" -arch arm64 \
  "$PROJ_DIR/mac/main_mac.mm" \
  "${FRAMEWORKS[@]}" \
  -o "$BUILD_DIR/CatCursor_arm64"
strip -x "$BUILD_DIR/CatCursor_arm64"

echo "==> Merging into Universal2 (x86_64 + arm64) binary..."
lipo -create "$BUILD_DIR/CatCursor_x86_64" "$BUILD_DIR/CatCursor_arm64" \
  -output "$BUILD_DIR/CatCursor_universal"

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

# Clean legacy per-arch bundles if present
rm -rf "$DIST_DIR"/CatCursor-Intel-x86_64* \
       "$DIST_DIR"/CatCursor-AppleSilicon-arm64* \
       "$DIST_DIR"/CatCursor-Universal* \
       "$DIST_DIR/CatCursor.app" \
       "$DIST_DIR/CatCursor-macOS-Universal.zip"

STAGED_APP="$STAGE_DIR/CatCursor.app"
FINAL_APP="$DIST_DIR/CatCursor.app"
FINAL_ZIP="$DIST_DIR/CatCursor-macOS-Universal.zip"

mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources"
cp "$BUILD_DIR/CatCursor_universal" "$STAGED_APP/Contents/MacOS/CatCursor"
chmod +x "$STAGED_APP/Contents/MacOS/CatCursor"
cp "$BUILD_DIR/AppIcon.icns" "$STAGED_APP/Contents/Resources/AppIcon.icns"
if [[ -f "$BUILD_DIR/cat.metallib" ]]; then
  cp "$BUILD_DIR/cat.metallib" "$STAGED_APP/Contents/Resources/cat.metallib"
else
  cp "$PROJ_DIR/mac/cat_shader.metal" "$STAGED_APP/Contents/Resources/cat_shader.metal"
fi

cat > "$STAGED_APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>CatCursor</string>
    <key>CFBundleExecutable</key>
    <string>CatCursor</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.catcursor.native</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>CatCursor</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_BUILD}</string>
    <key>LSMinimumSystemVersion</key>
    <string>${MIN_MACOS}</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

echo "==> Signing & packaging Universal2 CatCursor.app..."
xattr -cr "$STAGED_APP"
codesign --force --deep --sign - "$STAGED_APP"
codesign --verify --deep --strict "$STAGED_APP"

ditto -c -k --norsrc --keepParent "$STAGED_APP" "$FINAL_ZIP"
ditto --norsrc "$STAGED_APP" "$FINAL_APP"

APP_KB=$(du -sk "$STAGED_APP" | awk '{print $1}')
ZIP_KB=$(du -sk "$FINAL_ZIP" | awk '{print $1}')
echo "    Built & signed Universal2 -> $FINAL_APP (${APP_KB} KB, zip ${ZIP_KB} KB)"
file "$FINAL_APP/Contents/MacOS/CatCursor"
echo "==> Done!"
