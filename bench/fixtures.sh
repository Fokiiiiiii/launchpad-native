#!/bin/bash
# Makes N small apps with real icons in ~/Applications/Bench.
set -eu
N="${1:-120}"
DIR="$HOME/Applications/Bench"
mkdir -p "$DIR"
icons=(/System/Library/CoreServices/CoreTypes.bundle/Contents/Resources/*.icns)
for i in $(seq 1 "$N"); do
  app="$DIR/Bench $(printf %03d "$i").app"
  mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
  cp /usr/bin/true "$app/Contents/MacOS/x"
  cp "${icons[$((i % ${#icons[@]}))]}" "$app/Contents/Resources/icon.icns"
  cat > "$app/Contents/Info.plist" <<P
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.bench.app$i</string>
<key>CFBundleName</key><string>Bench $i</string>
<key>CFBundleExecutable</key><string>x</string>
<key>CFBundleIconFile</key><string>icon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
</dict></plist>
P
done
