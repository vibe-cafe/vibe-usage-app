#!/bin/bash
set -euo pipefail

# The CLI launcher is owned by vibe-cafe/vibe-usage-windows. This
# repository carries a byte-for-byte copy at VibeUsage/Resources/ (approved
# 2026-11-14, 《Mac 自带 Node 方案》§2.2). Change it there first, then copy it.
#
# Usage:
#   ./scripts/check-cli-bootstrap.sh --worktree <Windows checkout>   # local, includes uncommitted edits
#   ./scripts/check-cli-bootstrap.sh --github <ref>   # CI: compare with that ref on GitHub
#   ./scripts/check-cli-bootstrap.sh --sibling        # release: compare with origin/main of
#                                                     # the vibe-usage-windows checkout beside
#                                                     # this repository (VIBE_USAGE_WINDOWS_REPO
#                                                     # overrides its location)

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LOCAL="$PROJECT_DIR/VibeUsage/Resources/cli-bootstrap.mjs"
NATIVE_PATH="native/resources/cli-bootstrap.mjs"
TAURI_PATH="src-tauri/resources/cli-bootstrap.mjs"

EXPECTED="$(mktemp -t vibe-usage-bootstrap)"
trap 'rm -f "$EXPECTED"' EXIT

case "${1:-}" in
    --worktree)
        [[ $# -eq 2 ]] || { echo "Usage: $0 --worktree <Windows checkout>" >&2; exit 1; }
        SOURCE="Windows worktree at $2"
        ;;
    --github)
        [[ $# -eq 2 ]] || { echo "Usage: $0 --github <ref>" >&2; exit 1; }
        SOURCE="vibe-cafe/vibe-usage-windows@$2"
        ;;
    --sibling)
        # In a worktree, the sibling sits next to the main checkout, not next to
        # the worktree directory.
        COMMON_DIR="$(git -C "$PROJECT_DIR" rev-parse --path-format=absolute --git-common-dir)" || exit 1
        MAIN_CHECKOUT="$(cd "$COMMON_DIR/.." && pwd)"
        WINDOWS_REPO="${VIBE_USAGE_WINDOWS_REPO:-$MAIN_CHECKOUT/../vibe-usage-windows}"
        if [[ ! -d "$WINDOWS_REPO/.git" && ! -f "$WINDOWS_REPO/.git" ]]; then
            echo "ERROR: vibe-usage-windows checkout not found at $WINDOWS_REPO (set VIBE_USAGE_WINDOWS_REPO)" >&2
            exit 1
        fi
        git -C "$WINDOWS_REPO" fetch --quiet origin main || exit 1
        COMMIT="$(git -C "$WINDOWS_REPO" rev-parse --short origin/main)" || exit 1
        SOURCE="vibe-usage-windows origin/main ($COMMIT)"
        ;;
    *)
        echo "Usage: $0 --github <ref> | --sibling | --worktree <Windows checkout>" >&2
        exit 1
        ;;
esac

for WINDOWS_PATH in "$NATIVE_PATH" "$TAURI_PATH"; do
    case "$1" in
        --worktree)
            # Bash's -e also fails on permission errors. Only a missing path allows fallback.
            if ! INFO="$(LC_ALL=C stat "$2/$WINDOWS_PATH" 2>&1)"; then
                [[ "$INFO" == *": No such file or directory" ]] && continue
                echo "$INFO" >&2
                exit 1
            fi
            cp "$2/$WINDOWS_PATH" "$EXPECTED" || exit 1
            ;;
        --github)
            if ! STATUS="$(curl -sSL --retry 3 -o "$EXPECTED" -w '%{http_code}' \
                "https://raw.githubusercontent.com/vibe-cafe/vibe-usage-windows/$2/$WINDOWS_PATH")"; then
                echo "ERROR: Could not fetch $SOURCE:$WINDOWS_PATH" >&2
                exit 1
            fi
            case "$STATUS" in
                200) ;;
                404) continue ;;
                *) echo "ERROR: HTTP $STATUS for $SOURCE:$WINDOWS_PATH" >&2; exit 1 ;;
            esac
            ;;
        --sibling)
            if ! ENTRY="$(git -C "$WINDOWS_REPO" ls-tree --name-only "$COMMIT" -- "$WINDOWS_PATH")"; then
                echo "ERROR: Could not check $SOURCE:$WINDOWS_PATH" >&2
                exit 1
            fi
            [[ -n "$ENTRY" ]] || continue
            if ! git -C "$WINDOWS_REPO" show "$COMMIT:$WINDOWS_PATH" > "$EXPECTED"; then
                echo "ERROR: Could not read $SOURCE:$WINDOWS_PATH" >&2
                exit 1
            fi
            ;;
    esac

    if cmp -s "$EXPECTED" "$LOCAL"; then
        echo "    cli-bootstrap.mjs matches $SOURCE:$WINDOWS_PATH"
        exit 0
    fi
    echo "ERROR: VibeUsage/Resources/cli-bootstrap.mjs differs from $SOURCE:$WINDOWS_PATH." >&2
    echo "       The Windows repository owns this file: change it there, then copy it byte for byte." >&2
    exit 1
done

echo "ERROR: Neither $NATIVE_PATH nor $TAURI_PATH found in $SOURCE." >&2
exit 1
