#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ -n "${FRAME_VLCKIT_PACKAGE:-}" ]]; then
    cd "$FRAME_VLCKIT_PACKAGE"
    pwd
    exit
fi
folder="$PWD/Build/VLCKit-3.7.3"
package="$folder/VLCKit - binary package"
archive="$folder/VLCKit.tar.xz"
mkdir -p "$folder"
if [[ ! -f "$archive" ]]; then
    curl --fail --location --retry 3 --output "$archive.part" \
        https://download.videolan.org/pub/cocoapods/prod/VLCKit-3.7.3-319ed2c0-79128878.tar.xz
    mv "$archive.part" "$archive"
fi
echo "019afdae4e2e2d0f3ac325fac8f7ba0af25dca70b9d157df7d60db88e0be8e5d  $archive" | shasum -a 256 -c - >&2
if [[ ! -f "$folder/.extracted" ]]; then
    tar -xf "$archive" -C "$folder"
    touch "$folder/.extracted"
fi
printf '%s\n' "$package"
