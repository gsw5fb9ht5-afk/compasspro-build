#!/bin/bash
set -e

cd "$(dirname "$0")"
ROOT_DIR="$(pwd)"
BUILD_DIR="$ROOT_DIR/build"
STAGE_DIR="$BUILD_DIR/deb_stage"

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR" "$STAGE_DIR"

SDK_PATH=$(xcrun --sdk iphoneos --show-sdk-path)
CLANG=$(xcrun --sdk iphoneos -f clang)
STRIP=$(xcrun --sdk iphoneos -f strip)

echo "=== 1. Building NavixPlus.app (arm64 + arm64e) ==="
xcodebuild -project "$ROOT_DIR/App/NavixPlus.xcodeproj" \
    -scheme NavixPlus \
    -configuration Release \
    -derivedDataPath "$BUILD_DIR/DerivedData" \
    -destination 'generic/platform=iOS' \
    ARCHS="arm64 arm64e" \
    ONLY_ACTIVE_ARCH="NO" \
    CODE_SIGNING_ALLOWED="NO" \
    CODE_SIGNING_REQUIRED="NO" \
    CODE_SIGN_IDENTITY="" \
    PRODUCT_BUNDLE_IDENTIFIER="com.navixplus.atlas"

DD_APP="$BUILD_DIR/DerivedData/Build/Products/Release-iphoneos/NavixPlus.app"
if [ ! -d "$DD_APP" ]; then
    echo "ERROR: NavixPlus.app not found at $DD_APP"
    exit 1
fi

APP_OUT="$BUILD_DIR/NavixPlus.app"
cp -R "$DD_APP" "$APP_OUT"
codesign --remove "$APP_OUT" 2>/dev/null || true
rm -rf "$APP_OUT/_CodeSignature" "$APP_OUT/embedded.mobileprovision"

/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.navixplus.atlas" "$APP_OUT/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName Navix+" "$APP_OUT/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleName NavixPlus" "$APP_OUT/Info.plist"

echo "Signing NavixPlus.app with ldid..."
ldid -S"$ROOT_DIR/App/entitlements.plist" "$APP_OUT/NavixPlus"

echo "=== 2. Building stealth CoreMapCache.dylib (Universal arm64 + arm64e) ==="
"$CLANG" -arch arm64 -arch arm64e \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min=15.0 \
    -fobjc-arc -fmodules -O2 \
    -dynamiclib \
    -install_name "@rpath/CoreMapCache.dylib" \
    -framework Foundation -framework CoreLocation -framework UIKit \
    "$ROOT_DIR/Tweak/CoreMapCache.m" \
    "$ROOT_DIR/Tweak/CMTStealth.m" \
    -o "$BUILD_DIR/CoreMapCache.dylib"

"$STRIP" -x "$BUILD_DIR/CoreMapCache.dylib"
ldid -S "$BUILD_DIR/CoreMapCache.dylib"

echo "=== Verification: CoreMapCache.dylib ==="
lipo -info "$BUILD_DIR/CoreMapCache.dylib"
otool -L "$BUILD_DIR/CoreMapCache.dylib"
if strings "$BUILD_DIR/CoreMapCache.dylib" | grep -qiE 'geranium|navix|fake|spoof|mock|jailbreak|mobilesubstrate|cydia|sileo|trollstore|frida|cycript|substrate'; then
    echo "ERROR: Unwanted string leaked into CoreMapCache.dylib!"
    strings "$BUILD_DIR/CoreMapCache.dylib" | grep -iE 'geranium|navix|fake|spoof|mock|jailbreak|mobilesubstrate|cydia|sileo|trollstore|frida|cycript|substrate' || true
    exit 1
fi
echo "Stealth string scan on CoreMapCache.dylib: CLEAN"

echo "=== 3. Building mapcachesync helper (arm64 + arm64e) ==="
"$CLANG" -arch arm64 -arch arm64e \
    -isysroot "$SDK_PATH" \
    -miphoneos-version-min=15.0 \
    -fobjc-arc -O2 \
    -framework Foundation \
    "$ROOT_DIR/Helper/mapcachesync.m" \
    -o "$BUILD_DIR/mapcachesync"

"$STRIP" -x "$BUILD_DIR/mapcachesync"
ldid -S"$ROOT_DIR/Helper/entitlements.plist" "$BUILD_DIR/mapcachesync"

echo "=== 4. Staging Roothide .deb package ==="
mkdir -p "$STAGE_DIR/DEBIAN"
mkdir -p "$STAGE_DIR/Applications"
mkdir -p "$STAGE_DIR/Library/MobileSubstrate/DynamicLibraries"
mkdir -p "$STAGE_DIR/usr/libexec"
mkdir -p "$STAGE_DIR/var/mobile/Library/Preferences"

tr -d '\r' < "$ROOT_DIR/layout/DEBIAN/control" > "$STAGE_DIR/DEBIAN/control"
tr -d '\r' < "$ROOT_DIR/layout/DEBIAN/postinst" > "$STAGE_DIR/DEBIAN/postinst"
tr -d '\r' < "$ROOT_DIR/layout/DEBIAN/prerm" > "$STAGE_DIR/DEBIAN/prerm"

cp -R "$APP_OUT" "$STAGE_DIR/Applications/NavixPlus.app"
cp "$BUILD_DIR/CoreMapCache.dylib" "$STAGE_DIR/Library/MobileSubstrate/DynamicLibraries/CoreMapCache.dylib"
cp "$ROOT_DIR/layout/Library/MobileSubstrate/DynamicLibraries/CoreMapCache.plist" "$STAGE_DIR/Library/MobileSubstrate/DynamicLibraries/CoreMapCache.plist"
cp "$BUILD_DIR/mapcachesync" "$STAGE_DIR/usr/libexec/mapcachesync"

INSTALLED_SIZE=$(du -ks "$STAGE_DIR" | awk '{print $1}')
echo "Installed-Size: $INSTALLED_SIZE" >> "$STAGE_DIR/DEBIAN/control"

chmod 0755 "$STAGE_DIR/DEBIAN" "$STAGE_DIR/DEBIAN/postinst" "$STAGE_DIR/DEBIAN/prerm"
chmod 0644 "$STAGE_DIR/DEBIAN/control" "$STAGE_DIR/Library/MobileSubstrate/DynamicLibraries/CoreMapCache.plist"
chmod 0755 "$STAGE_DIR/Library/MobileSubstrate/DynamicLibraries/CoreMapCache.dylib"

echo "=== 5. Packaging NavixPlus-Roothide.deb via dm.pl ==="
curl -fsSL "https://raw.githubusercontent.com/theos/dm.pl/master/dm.pl" -o "$BUILD_DIR/dm.pl"
sudo chown -R root:wheel "$STAGE_DIR"
sudo chmod 0755 "$STAGE_DIR/DEBIAN" "$STAGE_DIR/DEBIAN/postinst" "$STAGE_DIR/DEBIAN/prerm"
sudo chmod 4755 "$STAGE_DIR/usr/libexec/mapcachesync"
sudo perl "$BUILD_DIR/dm.pl" -Zgzip -b "$STAGE_DIR" "$BUILD_DIR/NavixPlus-Roothide.deb"
sudo chown "$(id -u):$(id -g)" "$BUILD_DIR/NavixPlus-Roothide.deb"

ls -lh "$BUILD_DIR/NavixPlus-Roothide.deb"
echo "=== Verification: NavixPlus.app & mapcachesync entitlements ==="
ldid -e "$APP_OUT/NavixPlus"
ldid -e "$BUILD_DIR/mapcachesync"
echo "=== Verification: .deb ar archive ==="
ar -tv "$BUILD_DIR/NavixPlus-Roothide.deb"
echo "Build complete: $BUILD_DIR/NavixPlus-Roothide.deb"
