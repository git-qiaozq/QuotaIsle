#!/bin/bash
# Build the hover panel app with the installed Command Line Tools.
set -euo pipefail
cd "$(dirname "$0")"
dest=${1:-"$HOME/Applications"}
mkdir -p "$dest"
dest=$(cd "$dest" && pwd)
stage=$(mktemp -d "$dest/.quotaisle-build.XXXXXX")
trap 'rm -rf "$stage"' EXIT
swift build -c release
bin=$(swift build -c release --show-bin-path)
bundle="$stage/QuotaIsle.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$bin/QuotaIsle" "$bundle/Contents/MacOS/QuotaIsle"
cp Packaging/Info.plist "$bundle/Contents/Info.plist"
plutil -remove CFBundleURLTypes "$bundle/Contents/Info.plist"
plutil -remove NSSupportsLiveActivities "$bundle/Contents/Info.plist"
cp AppIcon.icns probe/quota_probe.py "$bundle/Contents/Resources/"
plutil -lint "$bundle/Contents/Info.plist"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
if [[ -e "$dest/QuotaIsle.app" ]]; then
    if [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$dest/QuotaIsle.app/Contents/Info.plist")" != com.simaojiu.notchquota ]]; then
        echo "目标位置已有其他应用" >&2
        exit 1
    fi
    mv "$dest/QuotaIsle.app" "$stage/previous.app"
fi
if ! mv "$bundle" "$dest/QuotaIsle.app"; then
    if [[ -d "$stage/previous.app" ]]; then mv "$stage/previous.app" "$dest/QuotaIsle.app"; fi
    exit 1
fi
echo "$dest/QuotaIsle.app"
