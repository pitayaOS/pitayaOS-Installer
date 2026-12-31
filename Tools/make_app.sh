#!/bin/bash
# make_app.sh [open]: builds the app into build/ of this folder, with "open" it opens it as well. For everybody who would rather not start Xcode
# It needs no developer team and no administrator, and changes nothing outside of this folder but Xcode's caches
set -euo pipefail
cd "$(dirname "$0")/.."
name="pitayaOS Installer"; needed=27.3; app="build/$name.app"; log="build/build.log"

stop() { printf '\n%s\n' "$@" >&2; exit 1; }
is_new_enough() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }   # <version> <the least>
version_of() { /usr/bin/defaults read "$1/Contents/Info" CFBundleShortVersionString 2>/dev/null || true; }

[ "$(sysctl -n hw.optional.arm64 2>/dev/null || true)" = 1 ] || stop "$name needs a Mac with Apple silicon."
system="$(sw_vers -productVersion)"; is_new_enough "$system" 26.6 || stop "$name needs macOS 26.6 or later, as Xcode $needed does. This Mac has macOS $system."

# The Xcode that is chosen on this Mac, or else the newest one that is there: often the Command Line Tools are chosen, and they can't build an app
xcode=""; found=""
chosen="${DEVELOPER_DIR:-$(xcode-select -p 2>/dev/null || true)}"; chosen="${chosen%/Contents/Developer}"
while IFS= read -r place; do
    [ -x "$place/Contents/Developer/usr/bin/xcodebuild" ] || continue
    version="$(version_of "$place")"; [ -n "$version" ] || continue
    if [ -z "$found" ] || ! is_new_enough "$found" "$version"; then found="$version"; xcode="$place"; fi
    if [ "$place" = "$chosen" ] && is_new_enough "$version" "$needed"; then found="$version"; xcode="$place"; break; fi
done < <(printf '%s\n' "$chosen"; ls -d /Applications/Xcode*.app 2>/dev/null; mdfind "kMDItemCFBundleIdentifier == 'com.apple.dt.Xcode'" 2>/dev/null)
[ -n "$xcode" ] || stop "Xcode isn't on this Mac." "Get Xcode $needed or later from the App Store or from https://developer.apple.com/xcode/, open it once, and run this again."
is_new_enough "$found" "$needed" || stop "$name needs Xcode $needed or later. This Mac has Xcode $found." "Update it in the App Store, or get it from https://developer.apple.com/xcode/, and run this again."
export DEVELOPER_DIR="$xcode/Contents/Developer"; build="$DEVELOPER_DIR/usr/bin/xcodebuild"
if ! "$build" -license check > /dev/null 2>&1 || ! "$build" -checkFirstLaunchStatus > /dev/null 2>&1; then
    stop "Xcode $found isn't set up yet." "Open it once, agree to its license, wait until it has installed what it asks for, and run this again."
fi

mkdir -p build
echo "Building $name with Xcode $found. This takes about a minute."
if ! "$build" -project "$name.xcodeproj" -scheme "$name" -configuration Release -destination "platform=macOS,arch=arm64" -derivedDataPath build/DerivedData build > "$log" 2>&1; then
    grep -E "(^|[^a-z])error:" "$log" | sort -u | head -10 >&2 || true
    stop "The build failed. All that Xcode said is in $log."
fi
rm -rf "$app"; ditto "build/DerivedData/Build/Products/Release/$name.app" "$app"
echo "Done: $app"
if [ "${1:-}" = open ]; then open "$app"; fi
