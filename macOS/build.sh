#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
build="$PWD/.build"
app="$PWD/../dist/IOTPower.app"
mkdir -p "$build" "$app/Contents/MacOS" "$app/Contents/Frameworks" "$app/Contents/Resources" "$app/Contents/Helpers"

fetch() {
    local url="$1" archive="$2" digest="$3"
    if [ ! -f "$archive" ]; then
        curl --fail --location --silent --show-error --retry 2 --max-time 90 "$url" --output "$archive.partial"
        mv "$archive.partial" "$archive"
    fi
    printf '%s  %s\n' "$digest" "$archive" | shasum -a 256 --check --status
}
fetch https://codeload.github.com/lz4/lz4/tar.gz/refs/tags/v1.10.0 "$build/lz4.tar.gz" \
    537512904744b35e232912055ccf8ec66d768639ff3abe5788d90d792ec5f48b
fetch https://github.com/libusb/libusb/releases/download/v1.0.29/libusb-1.0.29.tar.bz2 "$build/libusb.tar.bz2" \
    5977fc950f8d1395ccea9bd48c06b3f808fd3c2c961b44b0c2e6e29fc3a70a85

fetch https://www.lua.org/ftp/lua-5.3.6.tar.gz "$build/lua.tar.gz" \
    fc5fd69bb8736323f026672b1b7235da613d7177e72558893a0bdcd320466d60

lz4="$build/lz4-1.10.0/lib"
usb="$build/libusb-1.0.29"
lua="$build/lua-5.3.6"
[ -d "$lz4" ] || tar -xf "$build/lz4.tar.gz" -C "$build"
[ -d "$usb" ] || tar -xf "$build/libusb.tar.bz2" -C "$build"

[ -d "$lua" ] || tar -xf "$build/lua.tar.gz" -C "$build"
lua_sources=()
for source in "$lua"/src/*.c; do
    case "$source" in */lua.c|*/luac.c) continue ;; esac
    lua_sources+=("$source")
done

executables=()
helpers=()
libraries=()
for arch in ${IOTPOWER_ARCHS:-arm64 x86_64}; do
    target="$build/$arch"
    mkdir -p "$target"
    for source in lz4 lz4frame lz4hc xxhash; do
        xcrun clang -arch "$arch" -mmacosx-version-min=13.0 -O2 -c "$lz4/$source.c" -o "$target/$source.o"
    done
    xcrun libtool -static -o "$target/liblz4.a" "$target/"{lz4,lz4frame,lz4hc,xxhash}.o

    (
        cd "$target"
        if [ ! -f config.h ] || ! grep -q "^/\* #undef HAVE_PIPE2 \*/$" config.h; then
            ac_cv_func_pipe2=no CC="$(xcrun -f clang)" CFLAGS="-arch $arch -mmacosx-version-min=13.0 -O2" \
                LDFLAGS="-arch $arch -mmacosx-version-min=13.0" \
                "$usb/configure" --build="$(uname -m)-apple-darwin" --host="$arch-apple-darwin" \
                --disable-static --enable-shared > configure.log 2>&1 || { cat configure.log >&2; exit 1; }
        fi
        make -s -j 4 -C libusb
    )
    cp "$target/libusb/.libs/libusb-1.0.0.dylib" "$target/libusb-1.0.0.dylib"
    install_name_tool -id @rpath/libusb-1.0.0.dylib "$target/libusb-1.0.0.dylib"
    xcrun swiftc -O -swift-version 5 -target "$arch-apple-macosx13.0" \
        -import-objc-header Sources/CLibraries.h -Xcc "-I$lz4" -Xcc "-I$usb/libusb" \
        Sources/*.swift "$target/liblz4.a" "$target/libusb-1.0.0.dylib" \
        -Xlinker -rpath -Xlinker @executable_path/../Frameworks -o "$target/IOTPower"
    xcrun clang -arch "$arch" -mmacosx-version-min=13.0 -O2 -DLUA_USE_MACOSX -I"$lua/src" \
        LuaHost/main.c "${lua_sources[@]}" -lm -o "$target/IOTPowerLua"
    helpers+=("$target/IOTPowerLua")
    executables+=("$target/IOTPower")
    libraries+=("$target/libusb-1.0.0.dylib")
done

xcrun lipo -create "${executables[@]}" -output "$app/Contents/MacOS/IOTPower"
xcrun lipo -create "${libraries[@]}" -output "$app/Contents/Frameworks/libusb-1.0.0.dylib"
xcrun lipo -create "${helpers[@]}" -output "$app/Contents/Helpers/IOTPowerLua"
ditto Resources/Lua "$app/Contents/Resources/Lua"
ditto Resources/Localization "$app/Contents/Resources"
sed -n '/^\* Copyright (C) 1994-2020 Lua.org, PUC-Rio/,$p' "$lua/src/lua.h" \
    | sed '/^\*\/$/d; s/^\* *//' > "$app/Contents/Resources/Lua-LICENSE.txt"
codesign --force --sign - "$app/Contents/Helpers/IOTPowerLua"
cp Info.plist "$app/Contents/Info.plist"
cp "$lz4/LICENSE" "$app/Contents/Resources/LZ4-LICENSE.txt"
sed -n '2,/^\*\//{ /^\*\//d; s/^\* *//; p; }' "$lz4/xxhash.c" > "$app/Contents/Resources/xxHash-LICENSE.txt"
cp "$usb/COPYING" "$app/Contents/Resources/libusb-LICENSE.txt"
codesign --force --sign - "$app/Contents/Frameworks/libusb-1.0.0.dylib"
codesign --force --sign - "$app"
printf '%s\n' "$app"
