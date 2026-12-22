#!/bin/zsh
# Explicit private preview, or a signed & notarized distribution candidate. Never package a cached app by default.
set -euo pipefail
scripts="$(cd "$(dirname "$0")" && pwd)"
[[ $# == 2 && "$1" == --preview || $# == 3 && "$1" == --release ]] || {
    echo 'Usage: build_dmg.sh --preview "…Preview….dmg" | --release SignedAndNotarized.app Output.dmg' >&2
    exit 2
}
out="${@[-1]}"
[[ "$out" == *.dmg && ! -e "$out" && ! -L "$out" ]] || { echo 'Choose an unused DMG path.' >&2; exit 2; }
work="$(mktemp -d "${TMPDIR:-/tmp}/sonleaf-stage.XXXXXX")"
trap 'rm -rf "$work"' EXIT
stage="$work/payload"
mkdir "$stage"
app="$stage/Sonleaf.app"
mode=()
if [[ "$1" == --preview ]]; then
    [[ "$(basename "$out")" == *Preview* ]] || { echo 'Internal builds must say Preview.' >&2; exit 2; }
    mode=(--preview)
    "$scripts/build_app.sh" "$app"
    printf 'Internal preview only. Not signed for public distribution. Do not share.\n' > "$stage/Preview.txt"
else
    python3 "$scripts/verify_public.py" "$2"
    ditto "$2" "$app"
fi
python3 "$scripts/verify_public.py" "${mode[@]}" "$app"
ln -s /Applications "$stage/Applications"
hdiutil create -volname "Sonleaf" -srcfolder "$stage" -format UDZO "$work/Sonleaf.dmg"
hdiutil verify "$work/Sonleaf.dmg"
mkdir -p "$(dirname "$out")"
cp -n "$work/Sonleaf.dmg" "$out"
cmp "$work/Sonleaf.dmg" "$out"
shasum -a 256 "$out"
