#!/bin/zsh
# Builds Koma.app (Apple Silicon + Intel) with exiftool bundled, and puts a zip in dist/.
# Quick build for this Mac only: ./build.sh quick
set -e
cd "$(dirname "$0")"
APP=build/Koma.app
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" dist

# Apple Silicon: libjpeg-turbo next to the hardware JPEG decoder (vendor/libjpeg-turbo, rebuilt with its build.sh).
# Intel: ImageIO only.
TJ=vendor/libjpeg-turbo
TURBO=()
if [[ -f $TJ/lib/arm64/libturbojpeg.a && -f $TJ/include/turbojpeg.h ]]; then
  TURBO=(-D TURBO -import-objc-header $TJ/Bridging.h -Xcc -I$TJ/include -L$TJ/lib/arm64 -lturbojpeg)
else
  echo "libjpeg-turbo not found in $TJ: building with ImageIO only (run $TJ/build.sh to add it)"
fi

if [[ "$1" == "quick" ]]; then
  swiftc -O -target arm64-apple-macos14 $TURBO -o "$APP/Contents/MacOS/Koma" src/*.swift
else
  swiftc -O -target arm64-apple-macos14 $TURBO -o build/Koma-arm64 src/*.swift
  swiftc -O -target x86_64-apple-macos14 -o build/Koma-x86_64 src/*.swift
  lipo -create build/Koma-arm64 build/Koma-x86_64 -output "$APP/Contents/MacOS/Koma"
  rm build/Koma-arm64 build/Koma-x86_64
fi
cp app/Info.plist "$APP/Contents/"
cp app/AppIcon.icns "$APP/Contents/Resources/"

# Bundle license and third-party attribution notices inside the app bundle.
mkdir -p "$APP/Contents/Resources/Licenses"
cp LICENSE THIRD-PARTY.md "$APP/Contents/Resources/Licenses/"
if [[ -f "$TJ/LICENSE.md" ]]; then
  cp "$TJ/LICENSE.md" "$APP/Contents/Resources/Licenses/libjpeg-turbo-LICENSE.md"
fi
if [[ -f "$TJ/README.ijg" ]]; then
  cp "$TJ/README.ijg" "$APP/Contents/Resources/Licenses/libjpeg-turbo-README.ijg"
fi

# Bundle exiftool (Phil Harvey); it runs on the perl that ships with macOS.
# Set EXIFTOOL_DIR if yours is not the Homebrew one.
ET="${EXIFTOOL_DIR:-$(brew --prefix exiftool 2>/dev/null)/libexec}"
if [[ -f "$ET/bin/exiftool" ]]; then
  mkdir -p "$APP/Contents/Resources/exiftool/lib"
  cp "$ET/bin/exiftool" "$APP/Contents/Resources/exiftool/exiftool"
  cp -R "$ET/lib/perl5/Image" "$ET/lib/perl5/File" "$APP/Contents/Resources/exiftool/lib/"
  find "$APP/Contents/Resources/exiftool/lib" -name "*.pod" -delete
elif [[ -f "/Applications/Koma.app/Contents/Resources/exiftool/exiftool" ]]; then
  cp -R "/Applications/Koma.app/Contents/Resources/exiftool" "$APP/Contents/Resources/exiftool"
elif [[ -f "/Applications/Pitpick.app/Contents/Resources/exiftool/exiftool" ]]; then
  cp -R "/Applications/Pitpick.app/Contents/Resources/exiftool" "$APP/Contents/Resources/exiftool"
else
  echo "exiftool not found at $ET: the app will fall back to an installed exiftool"
fi

codesign --force --deep --sign - "$APP"
rm -f dist/Koma.zip
ditto -c -k --keepParent "$APP" dist/Koma.zip
echo "Done: $APP and dist/Koma.zip ($(du -h dist/Koma.zip | cut -f1))"
