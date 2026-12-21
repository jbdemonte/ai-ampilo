#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache"
export SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/ModuleCache"
python3 scripts/localize.py --check
# SwiftPM embeds the resource bundle's build path as a string literal. Build outside
# the user's home directory as well as removing compiler debug paths and symbols.
release_build=$(mktemp -d /tmp/ampilo-release.XXXXXX)
trap 'rm -rf "$release_build"' EXIT
swift build -c release --disable-sandbox --scratch-path "$release_build" \
    -Xswiftc -gnone -Xswiftc -file-prefix-map -Xswiftc "$PWD=/src/AIUsage" \
    -Xcc -g0 -Xcc "-ffile-prefix-map=$PWD=/src/AIUsage"
bin_dir=$(swift build -c release --show-bin-path --disable-sandbox --scratch-path "$release_build")
mkdir -p build
target="$PWD/build/AIUsage.app"
staging=$(mktemp -d "$PWD/build/.aiusage-bundle.XXXXXX")
cleanup() {
    if [[ -d "$staging/previous.app" && ! -e "$target" && ! -L "$target" ]]; then
        mv "$staging/previous.app" "$target" || return
    fi
    rm -rf "$staging"
    rm -rf "$release_build"
}
trap cleanup EXIT
bundle="$staging/AIUsage.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp -X "$bin_dir/AIUsage" "$bundle/Contents/MacOS/AIUsage"
cp -X "$bin_dir/aiusage-cli" "$bundle/Contents/MacOS/aiusage-cli"
strip -S "$bundle/Contents/MacOS/AIUsage" "$bundle/Contents/MacOS/aiusage-cli"
cp -X Sources/AIUsage/Resources/Info.plist "$bundle/Contents/Info.plist"
cp -X LICENSE "$bundle/Contents/Resources/LICENSE.txt"
ditto --noextattr --noacl "$bin_dir/AIUsage_AIUsageCore.bundle" "$bundle/Contents/Resources/AIUsage_AIUsageCore.bundle"
swift scripts/icon.swift "$staging/AppIcon.iconset"
iconutil -c icns "$staging/AppIcon.iconset" -o "$bundle/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$bundle/Contents/MacOS/aiusage-cli"
codesign --force --deep --sign - "$bundle"
codesign --verify --deep --strict "$bundle"
python3 scripts/check-release.py "$bundle"
if [[ -e "$target" || -L "$target" ]]; then mv "$target" "$staging/previous.app"; fi
mv "$bundle" "$target"
printf '%s\n' "$target"
