#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

arch="$(uname -m)"
lz4="$PWD/.build/lz4-1.10.0/lib"
usb="$PWD/.build/libusb-1.0.29/libusb"
library="$PWD/.build/$arch/liblz4.a"
app="$PWD/../dist/IOTPower.app"
frameworks="$app/Contents/Frameworks"
if [ ! -f "$library" ] || [ ! -f "$frameworks/libusb-1.0.0.dylib" ] || [ ! -x "$app/Contents/Helpers/IOTPowerLua" ]; then
    ./build.sh
fi
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
compiler_mode=(-Onone -g)
if [ "${1:-}" = "--stress" ]; then
    compiler_mode=(-O)
fi

sources=()
for source in Sources/*.swift; do
    [ "$source" = "Sources/IOTPowerApp.swift" ] || sources+=("$source")
done
xcrun swiftc "${compiler_mode[@]}" -target "$arch-apple-macosx13.0" -swift-version 5 -import-objc-header Sources/CLibraries.h \
    -Xcc "-I$lz4" -Xcc "-I$usb" "${sources[@]}" Tests/*.swift "$library" "$frameworks/libusb-1.0.0.dylib" \
    -Xlinker -rpath -Xlinker "$frameworks" -o "$temp/tests"
if [ "${1:-}" = "--stress" ]; then
    "$temp/tests" "$temp" "$app" raw
    "$temp/tests" "$temp" "$app" simple
    "$temp/tests" "$temp" "$app" windows-blocks
else
    reference="$PWD/../decompiled/IOTPower-Windows-CSharp.zip"
    if [ -f "$reference" ]; then
        mkdir "$temp/FirmwareReference"
        for fixture in hex a9000.bin iotpower-pro.bin; do
            /usr/bin/unzip -p "$reference" "recovered/assets/$fixture" > "$temp/FirmwareReference/$fixture"
        done
        /usr/bin/unzip -p "$reference" recovered/assets/scripts/cc_others.lua > "$temp/cc_others.lua"
    fi
    "$temp/tests" "$temp" "$app"
fi
