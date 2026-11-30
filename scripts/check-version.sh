#!/bin/bash
set -euo pipefail

# Validates that the marketing version is consistent across the three places it
# lives, and that the build number is a monotonically increasing integer.
#
# Run standalone, or via build-app.sh (which calls this first).
#   ./scripts/check-version.sh                 # release: build must beat every v* tag
#   ./scripts/check-version.sh --non-release   # other builds: that rule only warns
#
# Between releases main still carries the last tag's build number, so local,
# external-test, and rehearsal builds pass --non-release. The version-sync and
# integer checks apply to every build.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

APPCONFIG="$PROJECT_DIR/VibeUsage/Models/AppConfig.swift"
INFOPLIST="$PROJECT_DIR/VibeUsage/Info.plist"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

RELEASE=true
case "${1:-}" in
    "") ;;
    --non-release) RELEASE=false ;;
    *) fail "unknown argument: $1 (only --non-release is accepted)" ;;
esac

# Fails a release; for any other build prints a warning and continues.
build_number_problem() {
    if $RELEASE; then
        fail "$*"
    fi
    echo "WARNING: $* (not a release build, continuing)" >&2
}

[[ -f "$APPCONFIG" ]] || fail "missing $APPCONFIG"
[[ -f "$INFOPLIST" ]] || fail "missing $INFOPLIST"

CONFIG_VERSION=$(grep -E 'static let version' "$APPCONFIG" \
    | sed -E 's/.*"([^"]+)".*/\1/')

PLIST_SHORT=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$INFOPLIST")
PLIST_BUILD=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$INFOPLIST")

echo "AppConfig.version              = $CONFIG_VERSION"
echo "CFBundleShortVersionString    = $PLIST_SHORT"
echo "CFBundleVersion (build)        = $PLIST_BUILD"

if [[ "$CONFIG_VERSION" != "$PLIST_SHORT" ]]; then
    fail "AppConfig.version ($CONFIG_VERSION) != CFBundleShortVersionString ($PLIST_SHORT)"
fi

if ! [[ "$PLIST_BUILD" =~ ^[0-9]+$ ]]; then
    fail "CFBundleVersion ($PLIST_BUILD) must be a plain integer — Sparkle compares it numerically"
fi

# A preview may be on a different branch, or withdrawn from the feed.
# Its tag still reserves the build number. Release machines fetch all tags.
if git -C "$PROJECT_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    highest_build=-1
    while IFS= read -r tag; do
        if ! build=$(git -C "$PROJECT_DIR" show "$tag:VibeUsage/Info.plist" | plutil -extract CFBundleVersion raw -o - -) ||
            ! [[ "$build" =~ ^[0-9]+$ ]]; then
            build_number_problem "could not read integer CFBundleVersion from $tag"
        elif (( 10#$build > highest_build )); then
            highest_tag=$tag
            highest_build=$((10#$build))
        fi
    done < <(git -C "$PROJECT_DIR" tag --list 'v*')
    if (( 10#$PLIST_BUILD <= highest_build )); then
        build_number_problem "CFBundleVersion ($PLIST_BUILD) must exceed $highest_tag ($highest_build) across stable and preview"
    fi
fi

echo "Version check OK."
