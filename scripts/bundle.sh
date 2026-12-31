#!/bin/bash
# Builds dist/Sheer.app: release build, icon, Info.plist, FFmpeg libraries copied in, ad-hoc signature.
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=${VERSION:-0.1.0}
swift build -c release 2>&1 | grep -E "error|warning: unre|Compiling|Build complete" | tail -3
APP=dist/Sheer.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp .build/release/Sheer "$APP/Contents/MacOS/Sheer"
cp -R Localization/*.lproj "$APP/Contents/Resources/"

# Every icon size comes from one picture; scripts/make_icon.swift draws it.
ICONSET=$(mktemp -d)/Sheer.iconset
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
    sips -z $s $s assets/icon.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s * 2)) $((s * 2)) assets/icon.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Sheer.icns"

EXTS="mp4 m4v mov mkv webm avi wmv flv ts m2ts mts mpg mpeg vob ogv 3gp rm rmvb asf f4v divx mxf mp3 m4a flac wav aac ogg opus wma aiff ape"
EXT_XML=$(for e in $EXTS; do printf '<string>%s</string>' "$e"; done)
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Sheer</string>
    <key>CFBundleDisplayName</key><string>Sheer</string>
    <key>CFBundleIdentifier</key><string>app.sheer.player</string>
    <key>CFBundleExecutable</key><string>Sheer</string>
    <key>CFBundleIconFile</key><string>Sheer</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key><string>Media</string>
            <key>CFBundleTypeRole</key><string>Viewer</string>
            <key>LSHandlerRank</key><string>Alternate</string>
            <key>LSItemContentTypes</key>
            <array>
                <string>public.movie</string><string>public.video</string><string>public.audio</string>
                <string>public.mpeg-4</string><string>com.apple.quicktime-movie</string>
                <string>org.matroska.mkv</string><string>org.webmproject.webm</string>
                <string>public.avi</string><string>public.mpeg</string><string>public.mpeg-2-transport-stream</string>
            </array>
            <key>CFBundleTypeExtensions</key>
            <array>$EXT_XML</array>
        </dict>
    </array>
</dict>
</plist>
PLIST

python3 scripts/bundle_dylibs.py "$APP"
codesign --force -s - "$APP/Contents/MacOS/Sheer"
codesign --force -s - "$APP"
codesign --verify --deep "$APP" && echo "signature ok"
echo "$APP ($(du -sh "$APP" | cut -f1 | tr -d " "))"
