#!/bin/bash
# Skin lockdown regression (#191): the product skin host against a bare WebKit view, on a Release
# build, in a GUI login. CI, the release Mac and developers run this same command. Extra arguments
# go to `swift test` (for example --disable-sandbox inside an agent sandbox).
set -euo pipefail
cd "$(dirname "$0")/.."

commit=$(git rev-parse HEAD 2>/dev/null || echo unknown)
if [ -n "$(git status --porcelain 2>/dev/null)" ]; then
    commit="${commit}（有未提交改动）"
fi
echo "候选提交：${commit}"
echo "系统：macOS $(sw_vers -productVersion)（$(sw_vers -buildVersion)），$(uname -m)"

log=$(mktemp -t skin-lockdown)
trap 'rm -f "$log"' EXIT
VIBE_USAGE_TEST_SKIN_LOCKDOWN=1 swift test -c release "$@" \
    --filter 'SkinLockdownRegressionTests/testLockdownRegression' 2>&1 | tee "$log"

# swift test also exits 0 when the filter matches nothing; only the report's own line passes.
if ! grep -qF '皮肤封网回归结果：通过' "$log"; then
    echo "没有「皮肤封网回归结果：通过」这一行，本次不算通过。" >&2
    exit 1
fi
