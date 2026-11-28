#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

distribution="$(cd ../dist && pwd -P)"
app="$distribution/IOTPower.app"
codesign --verify --deep --strict "$app"
for binary in MacOS/IOTPower Helpers/IOTPowerLua Frameworks/libusb-1.0.0.dylib; do
    architectures="$(xcrun lipo -archs "$app/Contents/$binary")"
    case "$architectures" in
        "arm64 x86_64"|"x86_64 arm64") ;;
        *) printf 'Unexpected architectures for %s: %s\n' "$binary" "$architectures" >&2; exit 1 ;;
    esac
done
for license in Lua-LICENSE.txt LZ4-LICENSE.txt xxHash-LICENSE.txt libusb-LICENSE.txt Lua/LuaTask-LICENSE.txt; do
    if [ ! -s "$app/Contents/Resources/$license" ]; then
        printf 'Missing bundled license: %s\n' "$license" >&2
        exit 1
    fi
done

staging="$(mktemp -d "$distribution/.IOTPower-package.XXXXXXXX")"
trap 'rm -r "$staging"' EXIT
archive="$staging/IOTPower-macOS.zip"
ditto --norsrc --noextattr --noacl "$app" "$staging/IOTPower.app"

# Keep entry order and ZIP metadata independent of the checkout and build time.
(
    cd "$staging"
    export LC_ALL=C TZ=UTC
    unset ZIPOPT
    find IOTPower.app -exec touch -h -t 200001010000 {} +
    find IOTPower.app | sort | /usr/bin/zip -q -X -y "$archive" -@
)

ditto -x -k "$archive" "$staging/unpacked"
codesign --verify --deep --strict "$staging/unpacked/IOTPower.app"
diff -qr "$app" "$staging/unpacked/IOTPower.app"
(cd "$staging" && shasum -a 256 IOTPower-macOS.zip > IOTPower-macOS.zip.sha256)
mv -f "$archive" "$distribution/IOTPower-macOS.zip"
mv -f "$staging/IOTPower-macOS.zip.sha256" "$distribution/IOTPower-macOS.zip.sha256"
cat "$distribution/IOTPower-macOS.zip.sha256"
