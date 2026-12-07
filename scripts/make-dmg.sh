#!/bin/zsh
# Wraps the packaged app in a drag-to-install disk image for families installing by hand.
# Sparkle keeps updating from the zip; the image is only for the first install.
#   scripts/make-dmg.sh [path/to/小灯塔.app] [output.dmg]
set -euo pipefail

ROOT="${0:A:h:h}"
APP="${1:-$ROOT/outputs/小灯塔.app}"
OUTPUT="${2:-$ROOT/outputs/LittleBeacon-macOS.dmg}"
VERSION="$(plutil -extract CFBundleShortVersionString raw "$APP/Contents/Info.plist")"

[[ -d "$APP" ]] || { echo "app not found: $APP" >&2; exit 1; }
codesign --verify --deep --strict "$APP"

STAGING="$(mktemp -d)"
trap 'rm -rf "$STAGING"' EXIT
ditto "$APP" "$STAGING/小灯塔.app"
ln -s /Applications "$STAGING/应用程序"
cp "$ROOT/packaging/安装说明.txt" "$STAGING/安装说明.txt"
# TextEdit guesses the encoding of a plain text file; tell it, so the Chinese never shows garbled.
xattr -w com.apple.TextEncoding "UTF-8;134217984" "$STAGING/安装说明.txt"

rm -f "$OUTPUT"
hdiutil create -quiet -volname "小灯塔 $VERSION" -srcfolder "$STAGING" -fs HFS+ -format UDZO -ov "$OUTPUT"
hdiutil verify -quiet "$OUTPUT"
echo "$OUTPUT"
