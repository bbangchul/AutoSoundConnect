#!/bin/sh
set -eu
cd "$(dirname "$0")"
build="$PWD/build"
bundle="$build/AutoSoundConnect.app"
mkdir -p "$bundle/Contents/MacOS" "$build/swift"
# Keep AudioProbe.swift usable as a standalone Swift script.
ln -sf "$PWD/AudioProbe.swift" "$build/swift/main.swift"
swiftc -D MENU_APP -warnings-as-errors -target "$(uname -m)-apple-macos14.2" \
    -module-cache-path "$build/swift/cache" "$build/swift/main.swift" MenuApp.swift HandoffReceiver.swift \
    -o "$bundle/Contents/MacOS/AutoSoundConnect"
cp Info.plist "$bundle/Contents/Info.plist"
mkdir -p "$bundle/Contents/Resources"
cp play.txt pause.txt "$bundle/Contents/Resources/"
codesign --force --sign - --identifier local.autosoundconnect.menu "$bundle"
codesign --verify --strict "$bundle"
