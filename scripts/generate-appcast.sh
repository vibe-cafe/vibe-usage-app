#!/bin/bash
set -euo pipefail

# Seed dist/ with the published feeds as described in docs/RELEASING.md.
# Only the chosen seed and this release's ZIP enter Sparkle's archive scan.
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
dist="$PROJECT_DIR/dist"
plist="$PROJECT_DIR/VibeUsage/Info.plist"
stable="$dist/appcast.xml"
preview="$dist/preview-appcast.xml"
releases=https://github.com/vibe-cafe/vibe-usage-app/releases

mode=stable
case "${1:-}" in
    --stable|--preview) mode="${1#--}"; shift ;;
esac
if [[ $# != 2 || "$1" != --notes-file ]]; then
    echo "Usage: $0 [--stable | --preview] --notes-file <reviewed-notes.md>" >&2
    exit 2
fi
notes="$2"
seed="$stable"
set --
if [[ "$mode" == preview ]]; then
    seed="$preview"
    set -- --channel preview
fi

python3 "$SCRIPT_DIR/release_notes.py" "$notes" >/dev/null
"$SCRIPT_DIR/check-version.sh"
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist")
build=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$plist")
tag="${APPCAST_TAG:-v$version}"
bin="$PROJECT_DIR/.build/artifacts/sparkle/Sparkle/bin"

stage=$(mktemp -d "$dist/.appcast.XXXXXX")
trap 'rm -rf "$stage"' EXIT
ln "$dist/VibeUsage.zip" "$stage/VibeUsage.zip"
python3 -B "$SCRIPT_DIR/validate-appcast.py" --check-archive "$stage/VibeUsage.zip"
cp "$seed" "$stage/appcast.xml"
"$bin/generate_appcast" --download-url-prefix "$releases/download/$tag/" \
    --minimum-update-version 25 "$@" "$stage"
python3 "$SCRIPT_DIR/rewrite-appcast-enclosures.py" "$stage/appcast.xml" "$releases"
python3 "$SCRIPT_DIR/release_notes.py" "$notes" --embed "$stage/appcast.xml" "$seed" "$build"
signature=$(python3 -B "$SCRIPT_DIR/validate-appcast.py" "$mode" "$stable" "$preview" \
    "$stage/appcast.xml" "$dist/VibeUsage.zip" "$build" "$version" "$tag")
"$bin/sign_update" --verify "$dist/VibeUsage.zip" "$signature"

if [[ "$mode" == stable ]]; then
    cp "$stage/appcast.xml" "$stage/preview-appcast.xml"
    mv "$stage/appcast.xml" "$stable"
    mv "$stage/preview-appcast.xml" "$preview"
    echo "Generated identical stable and preview feeds in dist/"
else
    mv "$stage/appcast.xml" "$preview"
    echo "Generated $preview"
fi
