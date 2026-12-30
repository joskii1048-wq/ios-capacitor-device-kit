#!/bin/bash
# Run from the project root on macOS, after syncing the web assets and installing the plugins.
set -euo pipefail
out="${1:-artifacts}"
work="$(mktemp -d "${TMPDIR:-/tmp}/luma-device.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p "$out" "$work/stage/Payload"
test -f ios/App/App/public/index.html
test -f ios/App/App/capacitor.config.json
test -f node_modules/@capacitor/filesystem/Package.swift
xcodebuild -version
xcodebuild -project ios/App/App.xcodeproj -scheme App \
  -sdk iphoneos -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$work/Build" \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
  CODE_SIGN_ENTITLEMENTS="" COMPILER_INDEX_STORE_ENABLE=NO \
  -quiet build
app="$work/stage/Payload/Luma.app"
ditto --noextattr --norsrc "$work/Build/Build/Products/Release-iphoneos/App.app" "$app"
plist="$app/Info.plist"
read_info() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist"; }
version="$(read_info CFBundleShortVersionString)"
exe="$app/$(read_info CFBundleExecutable)"
test "$(read_info CFBundleIdentifier)" = 'app.luma.messenger'
test "$(read_info CFBundleSupportedPlatforms:0)" = 'iPhoneOS'
test "$(read_info DTPlatformName)" = 'iphoneos'
test -x "$exe"
test ! -e "$app/embedded.mobileprovision"
test ! -e "$app/_CodeSignature"
test -f "$app/Assets.car"
test -f "$app/capacitor.config.json"
diff -qr ios/App/App/public "$app/public"
xcrun lipo "$exe" -verify_arch arm64
xcrun vtool -show-build "$exe"
file "$exe"
ipa="$out/Luma-$version.ipa"
ditto -c -k --norsrc --noextattr --keepParent "$work/stage/Payload" "$ipa"
unzip -tq "$ipa"
shasum -a 256 "$ipa"
