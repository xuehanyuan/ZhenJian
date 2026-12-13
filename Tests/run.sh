#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
case "${1:-playback}" in
    playback) test_file=LocalViewingQA ;;
    geometry|geometry-mkv) test_file=ResizeGeometryQA ;;
    controls) test_file=ControlWidthQA ;;
    perf) test_file=ResizeQA ;;
    *) echo 'Usage: bash Tests/run.sh [playback|geometry|geometry-mkv|controls|perf]' >&2; exit 2 ;;
esac
app="$PWD/Build/帧间.app"
[[ -d "$app" ]] || { echo '请先运行 bash build.sh' >&2; exit 1; }
codesign --verify --deep --strict "$app"
command -v ffmpeg >/dev/null || { echo '测试需要 FFmpeg 和 libx264' >&2; exit 1; }
qa=$(mktemp -d)
trap 'rm -rf "$qa"' EXIT
mkdir -p "$qa/fixtures" "$qa/Contents/MacOS"
ffmpeg -loglevel error -f lavfi -i testsrc2=size=640x360:rate=30 -f lavfi -i anullsrc=r=48000:cl=stereo \
    -t 18 -c:v libx264 -preset ultrafast -g 30 -pix_fmt yuv420p -c:a aac "$qa/fixtures/A.mp4"
ffmpeg -loglevel error -i "$qa/fixtures/A.mp4" -c copy "$qa/fixtures/B.mkv"
printf 'Not a video\n' > "$qa/fixtures/not-video.txt"
export FRAME_FIXTURES="$qa/fixtures" FRAME_FIXTURE="$qa/fixtures/A.mp4"
if [[ "${1:-}" == geometry-mkv ]]; then export FRAME_FIXTURE="$qa/fixtures/B.mkv"; fi

sdk="$(bash scripts/vlckit.sh)/VLCKit.xcframework/macos-arm64_x86_64"
ln -s "$app/Contents/Frameworks" "$qa/Contents/Frameworks"
cargo build --release --locked --manifest-path Engine/Cargo.toml --target-dir "$qa/engine"
xcrun swiftc -O -D QA -swift-version 5 -module-name RedScreen -import-objc-header Sources/PlayerBridge.h \
    -F "$sdk" -Xcc "-I$sdk/VLCKit.framework/Headers" -framework VLCKit \
    Sources/*.swift "Tests/$test_file.swift" "$qa/engine/release/libredscreen_core.a" -o "$qa/Contents/MacOS/$test_file"
FRAME_QA_WEB="$app/Contents/Resources/Web" "$qa/Contents/MacOS/$test_file" | tee "$qa/result"
if [[ "$test_file" == LocalViewingQA ]]; then grep -qx 'PASS LocalViewingQA complete' "$qa/result"; fi
