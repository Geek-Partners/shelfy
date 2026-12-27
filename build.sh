#!/bin/zsh
# Builds build/Shelfy.app with Apple's own tools only. No packages are downloaded.
# A sign-local.sh next to this file (not in the repository) can sign with a certificate of your own,
# so macOS remembers the app's permissions after an update. Without it the app is signed ad hoc.
set -e
cd "${0:A:h}"
APP=build/Shelfy.app
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macosx14.0" Sources/*.swift -o "$APP/Contents/MacOS/Shelfy"
cp Info.plist "$APP/Contents/Info.plist"
cp Icon.icns "$APP/Contents/Resources/Icon.icns"
if [ -f sign-local.sh ]; then zsh sign-local.sh "$APP"; else codesign --force --sign - --options runtime "$APP"; fi
codesign --verify --strict "$APP" && echo "built $APP"
