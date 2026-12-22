#!/bin/zsh
# Build a clean sandboxed Sonleaf.app bundle from source and verify its payload & entitlements.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
app="${1:?Choose a new output .app path (e.g. /tmp/Sonleaf.app)}"
[[ "$app" == *.app && ! -e "$app" && ! -L "$app" ]] || { echo "Expected an unused .app path" >&2; exit 2; }
scratch="$(mktemp -d "${TMPDIR:-/tmp}/sonleaf-public.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
swift test --package-path "$root" --scratch-path "$scratch"
swift build -c release --package-path "$root" --scratch-path "$scratch" --product MeetingRecorderMac
bin="$(swift build -c release --package-path "$root" --scratch-path "$scratch" --show-bin-path)"
mkdir "$app"
c="$app/Contents"
mkdir -p "$c/MacOS" "$c/Resources"
cp "$bin/MeetingRecorderMac" "$c/MacOS/"
strip -S "$c/MacOS/MeetingRecorderMac"
cp "$root/Resources/Info.plist" "$c/"
for item in PrivacyInfo.xcprivacy AppIcon.icns zh_TW.lproj/InfoPlist.strings zh-Hant.lproj/InfoPlist.strings en.lproj/InfoPlist.strings zh-Hans.lproj/InfoPlist.strings; do
    mkdir -p "$(dirname "$c/Resources/$item")"
    cp "$root/Resources/$item" "$c/Resources/$item"
done
printf 'APPL????' > "$c/PkgInfo"
codesign --force --options runtime --sign - --entitlements "$root/Resources/MeetingRecorderMac.entitlements" "$app"
python3 "$root/scripts/verify_public.py" --preview "$app"
