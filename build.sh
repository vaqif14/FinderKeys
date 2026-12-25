#!/bin/sh
# Runs the unit tests, then builds and signs build/FinderKeys.app and the root loader
set -eu
cd "$(dirname "$0")"
APP=build/FinderKeys.app
mkdir -p "$APP/Contents/MacOS"
swiftc -swift-version 5 Sources/Core.swift Sources/Service.swift Tests/main.swift -o build/tests & T=$!
swiftc -O -swift-version 5 Sources/Core.swift Sources/Service.swift Sources/main.swift -o "$APP/Contents/MacOS/FinderKeys" & A=$!
swiftc -O -swift-version 5 Sources/Service.swift Loader/main.swift -o build/local.finderkeys.loader & R=$!
wait $T; wait $A; wait $R
build/tests
cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
codesign --force --options runtime --sign - build/local.finderkeys.loader
codesign --verify --strict "$APP" && echo "built $APP"
