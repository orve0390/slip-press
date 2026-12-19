#!/bin/zsh
# Builds CatPrint.app, the Mac Bluetooth sender for the X5HP printer. Needs Xcode command-line tools.
set -e
cd "$(dirname "$0")"
mkdir -p CatPrint.app/Contents/MacOS
cp Info.plist CatPrint.app/Contents/Info.plist
swiftc -O catprint.swift -o CatPrint.app/Contents/MacOS/catprint
codesign -s - --force CatPrint.app >/dev/null 2>&1
echo "built $(pwd)/CatPrint.app"
