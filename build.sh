#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
export PATH="$HOME/.cargo/bin:$PATH"
[ -x node_modules/.bin/vite ] || { echo '请先运行 npm ci' >&2; exit 1; }
mkdir -p Build
stage=$(mktemp -d "$PWD/Build/.build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/帧间.app"
contents="$app/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$resources" "$contents/Frameworks"
cp Info.plist "$contents/"
cp LICENSE THIRD_PARTY.md "$resources/"
FRAME_WEB_OUTPUT="$resources/Web" node_modules/.bin/vite build --config Web/vite.config.mjs

icons="$stage/AppIcon.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" Resources/AppIcon.png --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -z "$((size*2))" "$((size*2))" Resources/AppIcon.png --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$resources/AppIcon.icns"

package=$(bash scripts/vlckit.sh)
sdk="$package/VLCKit.xcframework/macos-arm64_x86_64"
runtime="$contents/Frameworks/VLCKit.framework"
cp "$package/COPYING.txt" "$resources/VLCKit-LICENSE.txt"
for arch in arm64 x86_64; do
    target="${arch/arm64/aarch64}-apple-darwin"
    MACOSX_DEPLOYMENT_TARGET=13.0 cargo build --locked --release --manifest-path Engine/Cargo.toml \
        --target "$target" --target-dir "$stage/engine"
    xcrun swiftc -Osize -swift-version 5 -module-name RedScreen -import-objc-header Sources/PlayerBridge.h \
        -target "$arch-apple-macos13.0" -F "$sdk" -Xcc "-I$sdk/VLCKit.framework/Headers" -framework VLCKit \
        Sources/*.swift "$stage/engine/$target/release/libredscreen_core.a" -o "$stage/$arch"
done
xcrun lipo -create "$stage/arm64" "$stage/x86_64" -output "$contents/MacOS/RedScreen"
xcrun strip -x "$contents/MacOS/RedScreen"
ditto "$sdk/VLCKit.framework" "$runtime"
mkdir "$stage/links"
mv "$runtime"/{Headers,PrivateHeaders,Modules} "$stage/links/"
mv "$runtime"/Versions/A/{Headers,PrivateHeaders,Modules} "$stage/"
xcrun strip -x "$runtime/Versions/A/VLCKit"
codesign --force --sign - "$runtime"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
if [[ -e Build/帧间.app ]]; then mv Build/帧间.app "$stage/previous.app"; fi
mv "$app" Build/
echo "已生成 Build/帧间.app"
