#!/bin/sh
# Regenerates Resources/AppIcon.icns from make-icon.swift. Run from app/ after changing the drawing.
set -e
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
swift Resources/make-icon.swift "$TMP/icon.png"
SET="$TMP/AppIcon.iconset"
mkdir "$SET"
for s in 16 32 128 256 512; do
    sips -z $s $s "$TMP/icon.png" --out "$SET/icon_${s}x${s}.png" >/dev/null
    d=$((s * 2))
    sips -z $d $d "$TMP/icon.png" --out "$SET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$SET" -o Resources/AppIcon.icns
echo "wrote Resources/AppIcon.icns"
