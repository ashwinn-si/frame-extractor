#!/bin/bash
# Builds "dist/Frame Extractor.app" and "dist/Frame Extractor.dmg".
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=1.1.1
APP="dist/Frame Extractor.app"
swift build -c release --product FrameExtractorApp
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/FrameExtractorApp "$APP/Contents/MacOS/Frame Extractor"
strip -x "$APP/Contents/MacOS/Frame Extractor"
WORK=$(mktemp -d)
mkdir "$WORK/AppIcon.iconset"
# No 16 or 32 px versions: macOS puts a grey frame around those, but scales the larger ones cleanly.
for s in 128 256 512; do
  sips -z $s $s Assets/AppIcon.png --out "$WORK/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) Assets/AppIcon.png --out "$WORK/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$WORK/AppIcon.iconset" -o "$APP/Contents/Resources/AppIcon.icns"
cp Vendor/x265/COPYING "$APP/Contents/Resources/x265-LICENSE.txt"
cat > "$APP/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.frameextractor</string>
<key>CFBundleName</key><string>Frame Extractor</string>
<key>CFBundleExecutable</key><string>Frame Extractor</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$VERSION</string>
<key>CFBundleVersion</key><string>3</string>
<key>LSMinimumSystemVersion</key><string>26.0</string>
<key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleDocumentTypes</key><array><dict>
<key>CFBundleTypeName</key><string>Video</string><key>CFBundleTypeRole</key><string>Viewer</string>
<key>LSHandlerRank</key><string>Alternate</string>
<key>LSItemContentTypes</key><array><string>public.movie</string></array></dict></array>
</dict></plist>
P
codesign --force --sign - "$APP"
codesign --verify --strict "$APP"
mkdir "$WORK/dmg"; cp -R "$APP" "$WORK/dmg/"; ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -ov -volname "Frame Extractor" -srcfolder "$WORK/dmg" -format UDZO "dist/Frame Extractor.dmg"
rm -rf "$WORK"
ls -lh "dist/Frame Extractor.dmg"
