#!/bin/sh
# Rebuild the app icon set + Logo imageset from design/BookmarkBizarre_logo.webp. Run from anywhere.
# xcrun swiftc, not `swift`: Xcode's compiler always matches the macOS SDK.
set -e
here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"
mkdir -p "$root/build/icon-tool"
xcrun swiftc -O "$here/render_icon.swift" -o "$root/build/icon-tool/render_icon"
"$root/build/icon-tool/render_icon" "$here/BookmarkBizarre_logo_drawer.webp" "$here/BookmarkBizarre_logo_drawer.webp" \
  "$root/BookmarkBizarre/Assets.xcassets/AppIcon.appiconset" \
  "$root/BookmarkBizarre/Assets.xcassets/Logo.imageset"
