#!/bin/zsh
# Builds the app the live scenes play on and installs it: Tests/live/install.sh [simulator name or UDID, the booted one by default]
set -e
here=${0:a:h}
app=$here/../../build/Live.app
mkdir -p $app
cp $here/Info.plist $app/
xcrun -sdk iphonesimulator swiftc -parse-as-library -O -target arm64-apple-ios26.0-simulator $here/App.swift -o $app/Live
codesign -s - -f $app 2>/dev/null
xcrun simctl install ${1:-booted} $app
