#!/bin/sh
# Build Macro Capture for Sony.app (release) into build/.
# Signing identity: SIGN_ID env var (default "-" = ad hoc). Hardened runtime is on.
set -e
cd "$(dirname "$0")"
# Default: the self-made "Capture Dev" identity if present (stable identity keeps Little Snitch rules valid), else ad hoc.
if [ -z "${SIGN_ID:-}" ]; then
    if security find-certificate -c "Capture Dev" >/dev/null 2>&1; then SIGN_ID="Capture Dev"; else SIGN_ID="-"; fi
fi
swift build -c release
BIN="$(swift build -c release --show-bin-path)/Viewfinder"
APP="build/Macro Capture for Sony.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Frameworks/CrAdapter"
cp "$BIN" "$APP/Contents/MacOS/Viewfinder"
cp Resources/Info.plist "$APP/Contents/Info.plist"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"  # drawn by Resources/make-icon.swift
# Sony SDK libraries: main dylibs in Frameworks, adapters in Frameworks/CrAdapter.
cp sdk/external/crsdk/*.dylib "$APP/Contents/Frameworks/"
cp sdk/external/crsdk/CrAdapter/*.dylib "$APP/Contents/Frameworks/CrAdapter/"
# ExifTool (a Perl script plus its library folder), run by the app with the system Perl.
# Taken from the installed copy (Homebrew layout or the stock distribution layout).
EXIF="$(command -v exiftool || true)"
if [ -z "$EXIF" ]; then echo "exiftool not found; install it (brew install exiftool) so it can be bundled" >&2; exit 1; fi
EXIF_REAL="$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$EXIF")"
EXIF_DIR="$(dirname "$EXIF_REAL")"
# Homebrew's bin/exiftool is a wrapper; the real script and library are under libexec.
for d in "$EXIF_DIR" "$EXIF_DIR/../libexec/bin"; do
    if [ -f "$d/exiftool" ] && [ -d "$d/lib/Image" ]; then EXIF_REAL="$d/exiftool"; EXIF_LIB="$d/lib"; break; fi
    if [ -f "$d/exiftool" ] && [ -d "$d/../lib/perl5/Image" ]; then EXIF_REAL="$d/exiftool"; EXIF_LIB="$d/../lib/perl5"; break; fi
done
if [ -z "${EXIF_LIB:-}" ]; then echo "cannot find ExifTool's script and Image/ library near $EXIF_REAL" >&2; exit 1; fi
mkdir -p "$APP/Contents/Resources/exiftool/lib"
cp "$EXIF_REAL" "$APP/Contents/Resources/exiftool/exiftool"
cp -R "$EXIF_LIB/Image" "$APP/Contents/Resources/exiftool/lib/"
mkdir -p "$APP/Contents/Resources/exiftool/lib/File"
cp "$EXIF_LIB/File/RandomAccess.pm" "$APP/Contents/Resources/exiftool/lib/File/"
cat > "$APP/Contents/Resources/exiftool/NOTICE.txt" <<'NOTICE'
This folder contains ExifTool by Phil Harvey (https://exiftool.org), distributed under the same
terms as Perl itself (the Artistic License or the GNU GPL). It is run by the app, not modified.
NOTICE
# Prove it runs on its own with a clean environment (no Homebrew, no PERL5LIB).
EXIF_VER="$(env -i /usr/bin/perl "$APP/Contents/Resources/exiftool/exiftool" -ver)" || { echo "bundled ExifTool does not run" >&2; exit 1; }
echo "bundled ExifTool $EXIF_VER"

chmod -R u+w "$APP"   # Homebrew's ExifTool files are read-only, and xattr and codesign need to write
xattr -cr "$APP"   # drop quarantine from the SDK copies
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Viewfinder"

# libgphoto2 (LGPL), for Sony bodies the SDK does not support. Only the PTP camera driver and the USB port driver
# are needed; the app points libgphoto2 at them (CAMLIBS, IOLIBS). Every Homebrew library they pull in is copied
# into Frameworks and referenced through @rpath.
GP="$(brew --prefix libgphoto2)"
GPRES="$APP/Contents/Resources/libgphoto2"
mkdir -p "$GPRES/camlibs" "$GPRES/iolibs"
cp "$GP"/lib/libgphoto2/*/ptp2.so "$GPRES/camlibs/"
cp "$GP"/lib/libgphoto2_port/*/usb1.so "$GPRES/iolibs/"
chmod u+w "$GPRES"/*/*.so
# Rewrites one binary's Homebrew references to @rpath, copying each library into Frameworks (once, recursively).
bundle_deps() {
    otool -L "$1" | tail -n +2 | awk '{print $1}' | grep '^/opt/homebrew/' | while read -r dep; do
        name="$(basename "$dep")"
        [ "$name" = "$(basename "$1")" ] && continue   # a library's own id
        install_name_tool -change "$dep" "@rpath/$name" "$1" 2>/dev/null
        if [ ! -f "$APP/Contents/Frameworks/$name" ]; then
            cp "$dep" "$APP/Contents/Frameworks/$name"
            chmod u+w "$APP/Contents/Frameworks/$name"
            install_name_tool -id "@rpath/$name" "$APP/Contents/Frameworks/$name" 2>/dev/null
            install_name_tool -add_rpath @loader_path "$APP/Contents/Frameworks/$name" 2>/dev/null || true
            bundle_deps "$APP/Contents/Frameworks/$name"
        fi
    done
}
bundle_deps "$APP/Contents/MacOS/Viewfinder"
for so in "$GPRES"/*/*.so; do
    install_name_tool -add_rpath @loader_path/../../../Frameworks "$so" 2>/dev/null
    bundle_deps "$so"
done
if otool -L "$APP/Contents/MacOS/Viewfinder" "$APP"/Contents/Frameworks/*.dylib "$GPRES"/*/*.so | grep -q '^\s*/opt/homebrew/'; then
    echo "a bundled binary still points into Homebrew" >&2; exit 1
fi

# Sign inside-out: libraries first, then the app.
for f in "$APP"/Contents/Frameworks/CrAdapter/*.dylib "$APP"/Contents/Frameworks/*.dylib "$GPRES"/*/*.so; do
    codesign --force --options runtime --sign "$SIGN_ID" "$f"
done
codesign --force --options runtime --entitlements Resources/Viewfinder.entitlements --sign "$SIGN_ID" "$APP"
codesign --verify --deep --strict "$APP" && echo "built and signed: $APP (identity: $SIGN_ID)"
