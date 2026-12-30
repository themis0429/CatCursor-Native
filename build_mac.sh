#!/usr/bin/env bash
set -euo pipefail

PROJ_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILD_DIR="$PROJ_DIR/build_mac"
DIST_DIR="$PROJ_DIR/dist_mac"
mkdir -p "$BUILD_DIR" "$DIST_DIR"

HOST_ARCH="$(uname -m)"
HOST_MACOS="$(sw_vers -productVersion | awk -F. '{print $1"."$2}')"
MIN_MACOS="${MIN_MACOS:-$HOST_MACOS}"
APP_VERSION="${APP_VERSION:-1.1.6}"
APP_BUILD="${APP_BUILD:-116}"
COMMON_FLAGS=(
  -std=c++20
  -O3
  -flto=full
  -ffast-math
  -fno-math-errno
  -fno-trapping-math
  -fomit-frame-pointer
  -arch "$HOST_ARCH"
  -mcpu=native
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
  -framework ImageIO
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

echo "==> Compiling Metal 3.2 shaders (cat_shader + glb_shader -> cat.metallib, $HOST_ARCH, macOS $MIN_MACOS)..."
rm -f "$BUILD_DIR/cat.air" "$BUILD_DIR/glb.air" "$BUILD_DIR/cat.metallib"
if xcrun -sdk macosx metal -std=metal3.2 -O3 -ffast-math -Wall -Wextra \
     -mmacosx-version-min="$MIN_MACOS" \
     -c "$PROJ_DIR/mac/cat_shader.metal" -o "$BUILD_DIR/cat.air" && \
   xcrun -sdk macosx metal -std=metal3.2 -O3 -ffast-math -Wall -Wextra \
     -mmacosx-version-min="$MIN_MACOS" \
     -c "$PROJ_DIR/mac/glb_shader.metal" -o "$BUILD_DIR/glb.air" && \
   xcrun -sdk macosx metallib "$BUILD_DIR/cat.air" "$BUILD_DIR/glb.air" -o "$BUILD_DIR/cat.metallib"; then
  echo "    Precompiled Metal library: $BUILD_DIR/cat.metallib"
else
  echo "    [WARN] Offline MetalToolchain unavailable; will bundle cat_shader.metal for runtime compilation."
fi

echo "==> Compiling native host binary ($HOST_ARCH, -mcpu=native, macOS $MIN_MACOS)..."
rm -f "$BUILD_DIR/CatCursor_x86_64" "$BUILD_DIR/CatCursor_universal"
clang++ "${COMMON_FLAGS[@]}" \
  "$PROJ_DIR/mac/main_mac.mm" \
  "${FRAMEWORKS[@]}" \
  -o "$BUILD_DIR/CatCursor_${HOST_ARCH}"
strip -x "$BUILD_DIR/CatCursor_${HOST_ARCH}"

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

# Clean legacy slices/archives if present
rm -rf "$DIST_DIR"/CatCursor-Intel-x86_64* \
       "$DIST_DIR"/CatCursor-AppleSilicon-arm64* \
       "$DIST_DIR"/CatCursor-Universal* \
       "$DIST_DIR/CatCursor.app" \
       "$DIST_DIR/CatCursor-macOS-Universal.zip" \
       "$DIST_DIR/CatCursor-macOS-${HOST_ARCH}.zip"

STAGED_APP="$STAGE_DIR/CatCursor.app"
FINAL_APP="$DIST_DIR/CatCursor.app"
FINAL_ZIP="$DIST_DIR/CatCursor-macOS-${HOST_ARCH}.zip"

mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources"
cp "$BUILD_DIR/CatCursor_${HOST_ARCH}" "$STAGED_APP/Contents/MacOS/CatCursor"
chmod +x "$STAGED_APP/Contents/MacOS/CatCursor"
cp "$BUILD_DIR/AppIcon.icns" "$STAGED_APP/Contents/Resources/AppIcon.icns"
if [[ -f "$BUILD_DIR/cat.metallib" ]]; then
  cp "$BUILD_DIR/cat.metallib" "$STAGED_APP/Contents/Resources/cat.metallib"
else
  cp "$PROJ_DIR/mac/cat_shader.metal" "$STAGED_APP/Contents/Resources/cat_shader.metal"
fi
if [[ -d "$DIST_DIR/skins" ]]; then
  echo "==> Bundling local 2D character skins from dist_mac/skins/..."
  ditto "$DIST_DIR/skins" "$STAGED_APP/Contents/Resources/skins"
fi
if [[ -d "$DIST_DIR/models" ]]; then
  echo "==> Bundling local 3D GLB models from dist_mac/models/..."
  ditto "$DIST_DIR/models" "$STAGED_APP/Contents/Resources/models"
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
</dict>
</plist>
EOF

echo "==> Signing & packaging native ${HOST_ARCH} CatCursor.app..."
xattr -cr "$STAGED_APP"
codesign --force --deep --sign - "$STAGED_APP"
codesign --verify --deep --strict "$STAGED_APP"

ditto -c -k --norsrc --keepParent "$STAGED_APP" "$FINAL_ZIP"
ditto --norsrc "$STAGED_APP" "$FINAL_APP"

APP_KB=$(du -sk "$STAGED_APP" | awk '{print $1}')
ZIP_KB=$(du -sk "$FINAL_ZIP" | awk '{print $1}')
echo "    Built & signed native (${HOST_ARCH}) -> $FINAL_APP (${APP_KB} KB, zip ${ZIP_KB} KB)"
file "$FINAL_APP/Contents/MacOS/CatCursor"
echo "==> Done!"
