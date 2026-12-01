#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift test
swift build -c release
app="$PWD/dist/Duika.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
install -m 755 .build/release/Duika "$app/Contents/MacOS/Duika"
# Release symbols can contain the builder's absolute source paths.
strip -S -x "$app/Contents/MacOS/Duika"
cp Info.plist "$app/Contents/Info.plist"
cp LICENSE "$app/Contents/Resources/LICENSE"
cp THIRD_PARTY_NOTICES.md "$app/Contents/Resources/THIRD_PARTY_NOTICES.md"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf '%s\n' "$app"
