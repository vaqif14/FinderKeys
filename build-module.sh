#!/bin/sh
# Builds and signs build/FinderKeys.osax
set -eu
cd "$(dirname "$0")"
O=build/FinderKeys.osax/Contents; mkdir -p "$O/MacOS"
clang -fobjc-arc -Wall -Werror=objc-method-access -Wno-deprecated-declarations -O1 -arch arm64e -mmacosx-version-min=15.0 -bundle Module/FinderKeys.m \
  -framework Cocoa -framework Carbon -framework QuartzCore -framework UniformTypeIdentifiers -o "$O/MacOS/FinderKeys"
cp Module/Info.plist "$O/Info.plist"
clang -fobjc-arc -Wall Tests/glyph.m -framework Cocoa -o build/glyph-test && build/glyph-test
codesign --force --sign - build/FinderKeys.osax
codesign --verify --strict build/FinderKeys.osax && echo "built build/FinderKeys.osax"
