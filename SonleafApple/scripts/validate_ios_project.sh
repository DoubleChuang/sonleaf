#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
SCRATCH_PATH="${TMPDIR:-/tmp}/sonleaf-ios-swift-build"
XCODE_DD_PATH="${TMPDIR:-/tmp}/sonleaf-ios-xcode-deriveddata"

echo "==> [1/5] Checking Info.plist, Entitlements, and project.pbxproj with plutil -lint"
plutil -lint \
  "$ROOT_DIR/MeetingRecorderIOS/Info.plist" \
  "$ROOT_DIR/MeetingRecorderIOS/MeetingRecorderIOS.entitlements" \
  "$ROOT_DIR/MeetingRecorderBroadcastExtension/Info.plist" \
  "$ROOT_DIR/MeetingRecorderBroadcastExtension/MeetingRecorderBroadcastExtension.entitlements" \
  "$ROOT_DIR/MeetingRecorderWatch/Info.plist" \
  "$ROOT_DIR/MeetingRecorderIOS.xcodeproj/project.pbxproj"

echo "==> [2/5] Validating project.pbxproj structure, file references, bundle IDs, and App Group parity"
python3 - "$ROOT_DIR" <<'PY'
import json
import os
import plistlib
import subprocess
import sys

root = sys.argv[1]
pbxproj_path = os.path.join(root, "MeetingRecorderIOS.xcodeproj", "project.pbxproj")
raw_json = subprocess.check_output(["plutil", "-convert", "json", "-o", "-", pbxproj_path])
pbx = json.loads(raw_json.decode("utf-8"))
objects = pbx["objects"]

# Verify targets
targets = {
    obj["name"]: obj
    for obj in objects.values()
    if obj.get("isa") == "PBXNativeTarget"
}
expected_targets = {
    "MeetingRecorderIOS",
    "MeetingRecorderBroadcastExtension",
    "MeetingRecorderIOSTests",
}
missing_targets = expected_targets - set(targets.keys())
if missing_targets:
    raise SystemExit(f"Missing targets in project.pbxproj: {missing_targets}")

# Build group parent map to resolve relative paths from mainGroup
root_obj = objects[pbx["rootObject"]]
main_group_id = root_obj["mainGroup"]
parent_path_by_child = {}

def walk_group(group_id, current_path):
    group = objects[group_id]
    grp_path = group.get("path", "")
    next_path = os.path.join(current_path, grp_path) if grp_path else current_path
    for child_id in group.get("children", []):
        child = objects[child_id]
        if child.get("isa") in ("PBXGroup", "PBXVariantGroup"):
            walk_group(child_id, next_path)
        elif child.get("isa") == "PBXFileReference":
            parent_path_by_child[child_id] = next_path

walk_group(main_group_id, root)

# Verify every PBXBuildFile references an existing object
for bf_id, bf in objects.items():
    if bf.get("isa") != "PBXBuildFile":
        continue
    if "fileRef" in bf:
        ref_id = bf["fileRef"]
        if ref_id not in objects:
            raise SystemExit(f"PBXBuildFile {bf_id} points to missing fileRef {ref_id}")
    elif "productRef" in bf:
        prod_id = bf["productRef"]
        if prod_id not in objects:
            raise SystemExit(f"PBXBuildFile {bf_id} points to missing productRef {prod_id}")
    else:
        raise SystemExit(f"PBXBuildFile {bf_id} has neither fileRef nor productRef")

# Verify every non-BUILT_PRODUCTS_DIR PBXFileReference resolves to an existing file on disk
checked_files = []
for ref_id, ref in objects.items():
    if ref.get("isa") != "PBXFileReference":
        continue
    if ref.get("sourceTree") == "BUILT_PRODUCTS_DIR":
        continue
    rel = ref.get("path")
    base = parent_path_by_child.get(ref_id, root)
    full = os.path.normpath(os.path.join(base, rel))
    if ref.get("lastKnownFileType") == "folder.assetcatalog":
        if not os.path.isdir(full):
            raise SystemExit(f"Missing referenced asset catalog directory on disk: {full} (ref={ref_id})")
        app_icon_png = os.path.join(full, "AppIcon.appiconset", "AppIcon-1024.png")
        if not os.path.isfile(app_icon_png):
            raise SystemExit(f"Missing iOS AppIcon-1024.png inside asset catalog: {app_icon_png}")
    elif not os.path.isfile(full):
        raise SystemExit(f"Missing referenced file on disk: {full} (ref={ref_id})")
    checked_files.append(os.path.relpath(full, root))

# Verify App Group entitlement parity & broadcast extension plist
app_ent = plistlib.load(open(os.path.join(root, "MeetingRecorderIOS/MeetingRecorderIOS.entitlements"), "rb"))
ext_ent = plistlib.load(open(os.path.join(root, "MeetingRecorderBroadcastExtension/MeetingRecorderBroadcastExtension.entitlements"), "rb"))
expected_group = ["group.dev.olk.sonleaf"]
if app_ent.get("com.apple.security.application-groups") != expected_group:
    raise SystemExit("App entitlements App Group mismatch")
if ext_ent.get("com.apple.security.application-groups") != expected_group:
    raise SystemExit("Broadcast extension entitlements App Group mismatch")

ext_plist = plistlib.load(open(os.path.join(root, "MeetingRecorderBroadcastExtension/Info.plist"), "rb"))
ns_ext = ext_plist.get("NSExtension", {})
if ns_ext.get("NSExtensionPointIdentifier") != "com.apple.broadcast-services-upload":
    raise SystemExit("Broadcast extension Info.plist missing com.apple.broadcast-services-upload")
if ns_ext.get("RPBroadcastProcessMode") != "RPBroadcastProcessModeSampleBuffer":
    raise SystemExit("Broadcast extension Info.plist missing RPBroadcastProcessModeSampleBuffer")

print(f"Verified 3 targets, {len(checked_files)} file references, entitlements, and extension plist.")
PY

echo "==> [3/5] Running swiftc -parse across all Swift source files"
SWIFT_FILES=()
while IFS= read -r -d '' file; do
  SWIFT_FILES+=("$file")
done < <(find "$ROOT_DIR/Sources" "$ROOT_DIR/Tests" "$ROOT_DIR/MeetingRecorderIOS" "$ROOT_DIR/MeetingRecorderWatch" "$ROOT_DIR/MeetingRecorderBroadcastExtension" "$ROOT_DIR/MeetingRecorderIOSTests" -name "*.swift" -print0 | sort -z)

for swift_file in "${SWIFT_FILES[@]}"; do
  swiftc -parse -swift-version 6 "$swift_file"
done
echo "Parsed ${#SWIFT_FILES[@]} Swift files cleanly."

echo "==> [4/5] Running MeetingRecorderCoreTests via SwiftPM (scratch path: $SCRATCH_PATH)"
SWIFT_TEST_ARGS=(test --package-path "$ROOT_DIR" --scratch-path "$SCRATCH_PATH")
CLT_TESTING_PLUGIN="/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
if [ -d "$CLT_TESTING_PLUGIN" ]; then
  SWIFT_TEST_ARGS+=(-Xswiftc -plugin-path -Xswiftc "$CLT_TESTING_PLUGIN")
fi
swift "${SWIFT_TEST_ARGS[@]}"

echo "==> [5/5] Checking for Xcode + iOS Simulator SDK"
if command -v xcodebuild >/dev/null 2>&1 && xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1; then
  echo "Xcode & iphonesimulator SDK detected. Running xcodebuild for generic/platform=iOS Simulator..."
  xcodebuild \
    -project "$ROOT_DIR/MeetingRecorderIOS.xcodeproj" \
    -scheme MeetingRecorderIOS \
    -destination "generic/platform=iOS Simulator" \
    -derivedDataPath "$XCODE_DD_PATH" \
    CODE_SIGNING_ALLOWED=NO \
    build
  echo "xcodebuild iOS Simulator build succeeded."
else
  echo "INFO: Full Xcode.app / iphonesimulator SDK is not installed on this host (CommandLineTools only)."
  echo "      Skipped xcodebuild iOS Simulator compile; plutil, pbxproj integrity, swiftc -parse, and MeetingRecorderCoreTests all passed."
fi
