# Releasing Vibe Usage

## Release-machine credentials

Multiple authorized Macs may hold the same signing identity and Sparkle key.
Adding a release Mac does not revoke or disable the original Mac; each machine
must independently pass the checks below. A historical report that credentials
exist only on one Mac is an inventory snapshot, not a one-device restriction.

Each Mac used for a production release must have all three of these items:

1. A valid `Developer ID Application: JIANZHONG ZHAO (8HGCD674ZS)` identity, including its private key.
2. A working `notarytool` Keychain profile named `VibeUsage-8HGCD674ZS` for team `8HGCD674ZS`,
   stored with `notarytool store-credentials`; it currently holds an App Store
   Connect API key of that team (`--key`/`--key-id`/`--issuer`).
3. The current Sparkle Ed25519 private key in the login Keychain.

Verify the Apple credentials with:

```bash
security find-identity -v -p codesigning
xcrun notarytool history --keychain-profile VibeUsage-8HGCD674ZS
```

Releases up to and including 0.7.4 used `Developer ID Application: Yin Ming
(D33463FWDZ)` and that team's `VibeUsage` profile; see "Signing identity
history" below.

## CLI dependency and release ordering

The app runs whatever `@vibe-cafe/vibe-usage@latest` resolves to, so a released
CLI must keep the contracts the app consumes (config JSON, sync output, and the
`quota` protocol with `schemaVersion` 1). Versions older than 0.11.0 have no
`quota` command at all — the app must report that as an actionable "update the
CLI" error instead of an empty card. Never reintroduce an exact-version pin:
pins rot silently and freeze users out of CLI fixes.

Before publishing the CLI, validate the actual local npm package:

```bash
node scripts/check-cli.mjs --from-local ../vibe-usage
node --test scripts/check-cli.test.mjs
```

Merge and publish that CLI version first (0.11.0 shipped the quota commands). Then run:

```bash
node scripts/check-cli.mjs
```

The default check downloads the current `latest` npm tarball and validates the
package's JSON config output, discovery, and all three quota adapters using
temporary directories without credentials. It ignores `VIBE_USAGE_CLI_PACKAGE`.
`build-app.sh` runs this check before creating a normal app bundle, so an
unpublished, missing, or incompatible CLI prevents packaging. `swift build`
alone only compiles the app and does not validate its runtime npm dependency.
If the planned version is taken before publication, update both CLI manifests
and `RuntimeDetector.defaultPackageSpecifier` to the reviewed version together.

Pre-publish Swift integration uses `VIBE_USAGE_CLI_PACKAGE` with the local
checkout and a temporary `VIBE_USAGE_CONFIG_DIR`; see `CLIBridgeTests`.
This verifies local compatibility and does not satisfy the production npm gate.

## Bundled Node

Ordinary builds ship the official Node.js named in `scripts/bundled-node.env`
at `Contents/Helpers/node` (approved 2026-11-14, 《Mac 自带 Node 方案》). Before
every release:

1. Check https://nodejs.org/dist/index.json for a newer `v24.*` patch. If there
   is one, copy the version and the two `node-v<version>-darwin-arm64.tar.xz` /
   `node-v<version>-darwin-x64.tar.xz` lines of its `SHASUMS256.txt` into
   `scripts/bundled-node.env` and commit that with the version bump.
   `scripts/fetch-node.sh` accepts a tarball only when its SHA256 equals both
   the published list and the pinned value.
2. `build-app.sh` re-signs the binary with `scripts/node.entitlements`
   (`allow-jit`, `allow-unsigned-executable-memory` — nothing else), refuses it
   if it carries `get-task-allow`, and runs the app's start-up probe, the
   shipped launcher and `check-cli.mjs` with the signed copy natively and, on
   Apple silicon, its Intel slice under Rosetta (Rosetta must be installed for
   `--notarize`).
3. After notarization, read `xcrun notarytool log <submission-id> --keychain-profile VibeUsage-8HGCD674ZS`
   and confirm it has no warnings about `Contents/Helpers/node`; check
   `codesign -d --entitlements - "dist/Vibe Usage.app/Contents/Helpers/node"`
   shows only the two entitlements, and `lipo -archs` on it says
   `x86_64 arm64`.

The CLI launcher `VibeUsage/Resources/cli-bootstrap.mjs` is a byte-for-byte
copy of `vibe-usage-windows` `native/resources/cli-bootstrap.mjs`. A release
build stops unless it equals `origin/main` of the `vibe-usage-windows` checkout
beside this repository (`scripts/check-cli-bootstrap.sh --sibling`; set
`VIBE_USAGE_WINDOWS_REPO` if it lives elsewhere). Change the launcher in the
Windows repository first.

Sparkle still receives a zip (`VibeUsage.zip`); only the DMG moved from UDZO
to ULMO compression, which macOS 10.15 and later open.

## App icons

Ordinary and external test builds share one icon step before signing.
`build-app.sh` uses Xcode 26 or later to compile
`VibeUsage/Resources/AppIcon.icon` with `actool` for the Mac deployment target.
It copies only `Assets.car` into the main app's `Contents/Resources`. Packaging
stops if compilation fails, the catalog lacks the layered `AppIcon`, or
`CFBundleIconName` in the packaged `Info.plist` does not name it.

macOS 26 and later use the layered icon. The catalog also contains flat
renditions for older systems. For readers that use `CFBundleIconFile`,
`iconutil` builds `AppIcon.icns` from `Assets.xcassets/AppIcon.appiconset`
up to 1024 × 1024. The ICNS emitted by `actool` tops out at 256 × 256.
The DMG and Sparkle ZIP carry the whole app. Check the app icon in Finder
and in the Dock after launch and after toggling 「在 Dock 中显示」.

## External test build

An external test build uses the production API and the normal per-user config,
but includes the local, redacted quota diagnostic exporter and embeds an exact
CLI checkout. Both repositories must be clean so the package can record the app
commit plus the CLI commit and package version. Build it only with the explicit
flags:

```bash
./scripts/build-app.sh \
  --external-test \
  --cli-source ../vibe-usage \
  --universal \
  --notarize
```

Do not generate or publish an Appcast for an external test build. Ordinary
Release builds omit the test-build JSONL diagnostic log (`TestDiagnosticLog`)
and its export UI, the separate Keychain namespace, and the bundled CLI at
compile time. They do include the whitelisted 「复制诊断信息」 summary and the
local last-10 sync history approved on 2026-11-09 (see `AGENTS.md`). When release credentials are not
available, omit `--notarize` to create an ad-hoc signed
`dist/VibeUsage-Test.zip`; testers must use macOS Control-click → Open. The
signed/notarized path remains the preferred wider-distribution artifact.

The external test build has no update feed, so it counts as stable for web
skins and has them while `AppConfig.skinsReleased` is on (see
[The skin switch](#the-skin-switch)). It shares the skin library and each
skin's small store with the installed release app
(`~/Library/Application Support/Vibe Usage/Skins` and `Skin Storage`); the
selected skin is saved in its own preferences.

## Adding another release Mac

Keep the original machine configured. Obtain the existing Developer ID
certificate **and its private key** from the authorized credential holder
(for example, a password-protected PKCS#12 export), import them into the new
Mac's Keychain, and configure a working `VibeUsage-8HGCD674ZS` notarization
profile there.
Then import and verify the existing Sparkle key as described below. A public
certificate alone cannot sign an app. No credential transfer or key rotation
is implied by a request to document these steps.

Changing to a different Apple Developer signing identity is a separate change:
update the build configuration and validate the installed-app upgrade path.
Sparkle's regular-app key rotation supports changing the Apple signing
certificate or the EdDSA key in an update, but not both at once. Merely adding
a release machine needs neither rotation nor a new signing identity.

### Signing identity history

- Up to and including 0.7.4: `Developer ID Application: Yin Ming (D33463FWDZ)`,
  notarized with that team's `VibeUsage` profile.
- From 0.7.5: `Developer ID Application: JIANZHONG ZHAO (8HGCD674ZS)`,
  notarized with `VibeUsage-8HGCD674ZS` (maintainer-approved 2026-11-11). The
  Sparkle key and `SUPublicEDKey` did not change, which is what lets installed
  0.5.4 (build 25) and later accept the differently signed update directly.
  The release gate for this switch is a local two-hop rehearsal before
  publishing: an installed 0.7.4 updates to the final notarized build through
  a local feed, and that build then updates once more to a local-only test
  build, proving that the newly signed app can still receive later updates.
  It also checks that an installed 0.5.3 pointed at the same local feed is
  offered 0.7.4, not 0.7.5.
- Installs of 0.5.3 (build 24) and earlier still embed the Sparkle key retired
  in 0.5.4, so for them a 0.7.5+ update changes both the key and the team and
  Sparkle would reject it. `scripts/generate-appcast.sh` passes
  `--minimum-update-version 25`, which stamps every new item with
  `sparkle:minimumUpdateVersion` 25; Sparkle hides such items from builds
  below 25, so those installs are offered 0.7.4 (build 40: old team, current
  key) first and reach the latest release from there. This only works while
  the 0.7.4 item stays in the feed, so seed `dist/appcast.xml` from the
  published feed before generating (see "Production release"). Do not remove
  the flag: `generate_appcast` only stamps the items it creates.
- Users who saved ZCode API keys in the app see a Keychain access prompt after
  the first launch of a build signed by a different team, because each
  Keychain item's access list trusts the old signature. The BigModel and Z.ai
  keys are separate items, so a user who saved both may be asked once for
  each. Choosing "Always Allow" ends the prompts for that item. Nothing else
  in the app depends on the signing team.
- The `8HGCD674ZS` certificate expires 2027-02-01 (issued under the G1
  intermediate). Replace it with a new certificate in the same team before the
  first release after that date and delete the expired one from Keychain; a
  same-team certificate needs no user-visible migration.

References: [Apple signing-identity export](https://developer.apple.com/documentation/xcode/sharing-your-teams-signing-certificates)
and [Sparkle key transfer and rotation](https://sparkle-project.org/documentation/).

The Sparkle key was rotated for `v0.5.4`. Every later release must use the
private key matching the current `SUPublicEDKey` in `VibeUsage/Info.plist`.
An older release Mac may still contain the retired key, so do not generate an
appcast there until the current key has been imported and verified.

On a Mac that already has the current key, export it to a secure location:

```bash
.build/artifacts/sparkle/Sparkle/bin/generate_keys \
  -x /secure/path/vibe-usage-sparkle-private-key
```

Transfer the file using an encrypted channel or encrypted removable storage.
The exported file is equivalent to a password: never commit it, attach it to an
issue, or leave an unencrypted copy in cloud storage.

On the destination Mac, pull the latest `main` branch, then import the key:

```bash
.build/artifacts/sparkle/Sparkle/bin/generate_keys \
  -f /secure/path/vibe-usage-sparkle-private-key
```

If the import reports a conflict, first back up the destination Mac's old key,
then remove its existing **Private key for signing Sparkle updates** item from
Keychain Access and retry the import.

Verify that the imported key matches the repository:

```bash
.build/artifacts/sparkle/Sparkle/bin/generate_keys -p
/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' VibeUsage/Info.plist
```

The two public keys must be identical before running
`scripts/generate-appcast.sh`. If they differ, stop: publishing an appcast with
the wrong private key will break automatic updates.

After the import succeeds, delete the transfer copy or move it into a durable,
encrypted backup. Keep at least one recoverable backup so a lost release Mac
does not require another signing-key rotation.

## Skin lockdown regression

Before every stable and every preview release, run the skin lockdown regression
on the release Mac, in a GUI login, on the candidate: the `main` commit that
`build-app.sh` will build for this release.

```bash
./scripts/skin-lockdown-regression.sh
```

With the Release build it takes a few minutes. A small window and a few brief
context menus appear while it runs; leave them alone.

It prints the commit and macOS version first and ends with
`皮肤封网回归结果：…`. Post those three lines as a comment on the version-bump
PR. If the commit line ends with `（有未提交改动）`, the run does not count:
clean the checkout and run it again. Only `通过` passes; the script exits
non-zero otherwise. `封堵失败` (lockdown failure), `环境无效` (invalid
environment) and `该能力没有阳性` (a capability with no positive control) all
block the release until resolved; the unverified items it lists never count as
passed. `本系统不适用` (not applicable on this system) is not a failure: it is
reported only when the bare control view has no such API on this macOS (today
only WebTransport), and it leaves that sample out of the required count.

### The skin switch

Skins are released to everyone. They first shipped to the preview channel
only (`AppConfig.skinsPreview`), and on 2026-12-06 the maintainer opened them
to stable users (「自定义皮肤可以开放给稳定版的用户了」) by setting
`AppConfig.skinsReleased` to `true`. Every build from that commit on has
skins: both update channels and builds without an update feed, which count
as stable (the external test build and `swift run`). Switching channels in
「设置 → 关于 → 更新」 no longer hides them. `skinsPreview` has no effect while
`skinsReleased` is on and stays `true`, so that withdrawing to preview users
changes one flag in `AppConfig` (plus the tests that pin it, below).

A user who chose a skin on the preview channel and then switched back to
稳定版 kept that saved choice, so the first build with
`skinsReleased` on shows their old skin again. This is by design; a right
click on the menu bar icon → 「恢复原生面板」 returns to the native panel.

Change the switch in a PR of its own. Before merging it, run the
command above on the candidate SHA on the release Mac and run
`testLinkPreviewByHand` on that SHA on a Mac with a Force Touch trackpad (see
AGENTS.md). Force click both links within 60 s: the control window first,
then click the other window's title bar and force click its link. Manually
dispatch **Skin lockdown** on the candidate branch and verify both jobs
passed on the same SHA. A switch-only PR falls outside the workflow's path
filters, and ordinary PR runs test the merge ref.

To withdraw skins, ship a higher `CFBundleVersion` with one of:

- `skinsReleased = false`, `skinsPreview = true`: back to preview users only.
  Stable users and the external test build lose the 自定义皮肤 tab and return to
  their base panel; a preview user who switches to 稳定版 loses it too.
- Both `false`: no distribution build has skins. Debug builds still turn
  them on with `VIBE_USAGE_SKINS=1`.

In the same PR, change the tests that pin the shipped switch to expect the
withdrawn behavior, or ordinary CI fails:
`SkinPanelTests.theShippedSwitchKeepsTheSkinThroughChannelChanges` (expects
`AppConfig.skinsReleased` on and the skin kept through channel changes) and
the last assertion of
`SkinPanelTests.aBuildWithoutAFeedUsesStableAndOnlyDebugHonorsTheEnvironment`
(a build without a feed has skins with the shipped flags).

A build without skins keeps each user's saved skin and its files; turning
skins on again in a later release restores the saved choice.

## Production release

Publish the first channel-capable build as a **stable** release. All normal
builds, including manually installed previews, use the same bundle identifier,
key and stable feed by default. External test builds have no feed. Fetch all
release tags before building. Keep tags for withdrawn previews: their build
numbers remain in use on installed Macs. Use a new build higher than every
stable and prerelease tag, including v0.9.0 (48), even on another branch.

```bash
git fetch origin --tags
./scripts/check-version.sh
./scripts/build-app.sh --universal --notarize
```

Keep the bundled Node and signing checks above. Run one release at a time.
Save the current latest stable tag and its public attachments in a temporary
directory. Use the same shell for the steps below. Stop on any failed download
or comparison. For the initial rollout from v0.8.1 only, omit both commands
that copy or download the as-yet unpublished preview feed. Start with a clean
dist directory for that rollout, and delete `dist/preview-appcast.xml` before
any rerun of it. The feed attached to the old 0.9.0 tag has
an unmarked prerelease item and is unsuitable as a seed.

```bash
repo=vibe-cafe/vibe-usage-app
releases="https://github.com/$repo/releases"
latest="$releases/latest/download"
base=$(gh api "repos/$repo/releases/latest" --jq .tag_name)
before=$(mktemp -d)
readback=$(mktemp -d)
curl -fL "$latest/appcast.xml" -o "$before/appcast.xml"
curl -fL "$latest/preview-appcast.xml" -o "$before/preview-appcast.xml"
cp "$before/appcast.xml" dist/appcast.xml
cp "$before/preview-appcast.xml" dist/preview-appcast.xml
tag="v$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' VibeUsage/Info.plist)"
```

The generator stages only this ZIP and the selected seed. Before Sparkle signs
the ZIP or writes the feed, `lipo -archs` checks that the app executable and
`Contents/Helpers/node` inside the ZIP both contain `arm64` and `x86_64`.
If either slice is missing, rebuild with `--universal`. The generator checks
the new item's channel, version, signature, byte length, minimum update build
25, fixed ZIP URL and both release notes. It also checks the retained historical
entries and the original build 40 signature and URL. Sparkle compares integer
builds. Both modes use `releases/download/<tag>/VibeUsage.zip`. Set
`APPCAST_TAG` for a nonstandard tag.

### Reviewed release notes

Review one UTF-8 Markdown file for both languages. Start with the exact line
`## zh-Hans` and use the exact line `## en` to start the English section. Each
marker appears once, in that order. Each section requires a non-empty
Markdown body with no images or raw HTML. Use `&lt;` to show a literal opening
angle bracket before a tag name.

```markdown
## zh-Hans

### 新增：

- 显示更新说明。

## en

### Added

- Show release notes.
```

Set `notes` to the reviewed file path. Keep the existing 新增：／改进：／修复：
style in its Chinese body. For either channel, extract that body for GitHub
using the same parser the appcast generator uses:

```bash
github_notes="$readback/github-release-notes.md"
python3 scripts/release_notes.py "$notes" > "$github_notes"
```

Stop if extraction fails. Pass `"$github_notes"` to
`gh release create --notes-file`. Pass the complete reviewed file to
`generate-appcast.sh --notes-file`. The generator embeds two Markdown
descriptions with `xml:lang="zh-Hans"` and `xml:lang="en"` in the new item.
Preserve retained items byte for byte, apart from the existing migration of
legacy enclosure URLs to their per-tag URLs. Keep release notes inline in the
feed.

### Stable release

Run `./scripts/generate-appcast.sh --stable --notes-file "$notes"`. It extends
the stable seed and copies the verified bytes to `preview-appcast.xml`. In a
draft release attach all four files.

```bash
gh release create "$tag" --draft --target "$(git rev-parse HEAD)" --title "$tag" --notes-file "$github_notes" \
  dist/VibeUsage.dmg dist/VibeUsage.zip dist/appcast.xml dist/preview-appcast.xml
gh release view "$tag" --json assets --jq '.assets[].name'
```

With maintainer release approval, publish that draft as latest
(`gh release edit "$tag" --draft=false --latest`). Verify
`gh api "repos/$repo/releases/latest" --jq .tag_name` returns this tag.
Fetch both public names and compare each to its locally validated file.
Fetch the per-tag ZIP and compare it to the signed archive:

```bash
curl -fL "$latest/appcast.xml" -o "$readback/appcast.xml"
curl -fL "$latest/preview-appcast.xml" -o "$readback/preview-appcast.xml"
cmp dist/appcast.xml "$readback/appcast.xml"
cmp dist/preview-appcast.xml "$readback/preview-appcast.xml"
curl -fL "$releases/download/$tag/VibeUsage.zip" -o "$readback/VibeUsage.zip"
cmp dist/VibeUsage.zip "$readback/VibeUsage.zip"
```

Both channels must offer the new stable build and retain build 40 before the
next preview ships.

### Public preview

Run `./scripts/generate-appcast.sh --preview --notes-file "$notes"`. Its seed is
the current online preview feed. Only the new entry receives
`sparkle:channel` = `preview`.
The last stable release and the bridge stay available. Publish the DMG, ZIP
and preview feed snapshot on the new tag with maintainer approval:

```bash
gh release create "$tag" --prerelease --latest=false --target "$(git rev-parse HEAD)" --title "$tag" --notes-file "$github_notes" \
  dist/VibeUsage.dmg dist/VibeUsage.zip dist/preview-appcast.xml
```

Read back the tag's three assets and compare them to the local files. Before
replacing the preview attachment, verify the latest tag still equals `$base`
and both public feeds still match the saved seeds. If either changed, fetch
the new baseline and regenerate. With those checks passed:

```bash
gh release upload "$base" dist/preview-appcast.xml --clobber
```

A failed clobber can leave the attachment missing. Immediately re-upload
`"$before/preview-appcast.xml"` to the **same** stable tag with `--clobber`
and verify its bytes. On success, repeat the public readback above: preview
must match the new local candidate, stable must match `$before/appcast.xml`
byte for byte, and latest must still be `$base`. Retain the last verified
preview attachment for rollback on that stable baseline.

### Withdrawal and acceptance

To withdraw one preview, put the previous verified preview feed from the same
stable baseline back under `preview-appcast.xml`. To pause all previews, upload
a copy of the current stable feed with the preview filename. Repeat the public
readback and mark the prerelease withdrawn on its own page. Installed builds
stay in place. Ship a higher signed repair build for users who installed it.
To retire the feature, serve stable bytes at both URLs, then release a higher
stable build without the option. Keep attaching stable bytes under both names
so existing preview clients can reach the repair.

Both channels use Sparkle's existing downloader. Checks target a public
GitHub attachment and carry no AI vendor account, so no egress-country lookup
is needed. Channel selection leaves automatic checks, automatic downloads and
system-profile preferences alone. If the proxy matrix below finds a route
that bypasses the user's settings, record the failing route and bring any
network change back for approval before rollout.

Before rollout, rehearse on an isolated Mac with test keys and local feeds:

| Starting state | Expected result |
|---|---|
| Build ≤24, build 47, or the old manual preview 48 | ≤24 goes through 40 first. Builds 40, 47 and 48 reach stable 49. |
| Stable 49, then preview selected | Stable ignores preview 50. Preview offers 50. Both offer stable 51. Equal and lower builds are ignored. |
| Installed 50, switch back | Keep 50 and wait for 51. An outstanding preview banner clears when the active session ends. |
| Preview downloaded and deferred, then switch back | No **new** previews. Sparkle 2.9.0 may offer the already deferred download again. Let the existing session finish before applying the selection. |
| Automatic checks off, open Settings or change channel | No background request. A fresh manual check requests only the selected feed. Both panel buttons use the same updater. |
| System proxy, PAC, proxy environment only, TUN, unavailable proxy | Check the feed and redirected download routes. No fallback bypassing the user's route, no vendor account headers. |

Route gate (#146; the approved plan asks for these on the packaged app with Sparkle running, never `swift run`). Use the local feed above, a stand-in proxy and a PAC served locally (the plan's appendix); keep a request log on the feed server. The gate also asks the routes of `objects.githubusercontent.com` and `release-assets.githubusercontent.com`, so the proxy settings under test must cover them.

| Starting state | Expected result |
|---|---|
| First check (no `SULastCheckTime`), no proxy | Checked at once, no refusal in the log. |
| Automatic check due / not due (`SULastCheckTime` more / less than 8 h ago) | Due: one check at launch. Not due: none until it is. |
| Updates on, no Vibe Usage account linked | Same as above: the gate does not depend on the account. |
| 「自动检查更新」 off | No background check, none made up after a held state; 「检查更新…」 still works. |
| PAC unreadable, PAC 404, or the PAC's proxy down when a check is due | The feed server sees no request. Once the PAC or proxy is back, exactly one background check within about 2 s to 1 min (at once on a proxy settings change). |
| Channel switched while a check is held | The made-up check asks the feed of the channel in use then, never the old one. |
| Manual 「检查更新…」 on an unsure route | Our own alert with the app's icon: 「暂时无法检查更新」, 「代理还没准备好，请稍后再试。」, one button 「好」 (English: "Can't Check for Updates Right Now", "Your proxy isn't ready yet. Please try again later.", "OK"); Sparkle is not called, the feed sees nothing, nothing is made up. Screenshot the real alert, dark and light, for the maintainer. |
| Proxy down after 「安装更新」, then back (download interrupted and resumed) | The download is not gated (it starts when the user installs, possibly long after the check): record whether it fails or goes direct (known gap, plan and vibe-usage-app#311). |

Before publishing either channel, use the packaged app to verify Sparkle's
update window in Simplified Chinese and English against both local feeds from
the isolated rehearsal above. Serve the fixtures with
`python3 -m http.server 8765 --bind 127.0.0.1 --directory "$rehearsal_dir"`.
Before ad-hoc signing the rehearsal app, set its `SUFeedURL` to
`http://localhost:8765/appcast.xml`. In the rehearsal checkout, point
`UpdaterViewModel.feedURLString(for:)` at
`http://localhost:8765/preview-appcast.xml` for the preview channel. The
delegate takes precedence over `SUFeedURL` there. Use local enclosure URLs in
both feeds.

Set `SUPublicEDKey` in the rehearsal host and update fixtures to the public
half of the EdDSA test pair used by `scripts/test-appcast-channels.py`. Sign
the fixture ZIPs with the matching test key via
`generate_appcast --ed-key-file "$rehearsal_key"`. Use the production Sparkle
key only for a real release.

Use a packaged host with the language declarations and a lower build number
than the offered fixture. Quit between runs and launch its executable with
`-AppleLanguages '(zh-Hans)'` or `-AppleLanguages '(en)'`. For each language,
check the window title, buttons and rendered Markdown. In the stable
channel verify the stable offer, and in preview verify the tagged preview
offer. Sparkle picks both the window language and the notes from the host
app's language preferences, so an older installed host can still show English
on its first update to a build with the language declarations.

Run `python3 scripts/test-appcast-channels.py` for the offline release gates.
After a Swift build, pass `--sparkle-bin .build/artifacts/sparkle/Sparkle/bin`
to include the signed fixture release sequence, as CI does.
Verify the real packaged app's scheduled and manual checks, install, switch-back
and proxy matrix separately before release.
