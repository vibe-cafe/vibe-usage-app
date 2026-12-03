"""Offline release gates. The fixtures stand in for two published GitHub attachments."""
import base64
from pathlib import Path
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
import zipfile


SCRIPTS = Path(__file__).resolve().parent
NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
XML_LANG = "{http://www.w3.org/XML/1998/namespace}lang"
ET.register_namespace("sparkle", NS[1:-1])
RELEASES = "https://github.com/vibe-cafe/vibe-usage-app/releases/download"
BRIDGE_SIGNATURE = "S/YNKAMivfdgf1Tb3TSIa1pjlGzxT3rTX7IPhO1IObALGH+CSv0Xw9tNZefKdbj9UfjIyK/YmcEoqa4OgElwCw=="
TEST_PUBLIC_KEY = base64.b64encode(bytes.fromhex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")).decode()
ZH_NOTES = "### 新增：\n\n- 显示 **更新说明** & 额度 < 1。"
EN_NOTES = "### Added\n\n- Show **release notes** & limits < 1."
REVIEWED_NOTES = f"## zh-Hans\n\n{ZH_NOTES}\n\n## en\n\n{EN_NOTES}\n"


def feed(path, builds, *, notes_build=None):
    root = ET.Element("rss")
    channel = ET.SubElement(root, "channel")
    for build, marker in builds:
        item = ET.SubElement(channel, "item")
        short = "0.7.4" if build == 40 else f"1.{build}"
        ET.SubElement(item, NS + "version").text = str(build)
        ET.SubElement(item, NS + "shortVersionString").text = short
        if marker:
            ET.SubElement(item, NS + "channel").text = marker
        if build > 40:
            ET.SubElement(item, NS + "minimumUpdateVersion").text = "25"
        ET.SubElement(item, "enclosure", {
            "url": f"{RELEASES}/v{short}/VibeUsage.zip",
            "length": "8473778" if build == 40 else "3",
            NS + "edSignature": BRIDGE_SIGNATURE if build == 40 else base64.b64encode(bytes([build]) * 64).decode(),
        })
        if build == notes_build:
            for language, text in [("zh-Hans", ZH_NOTES), ("en", EN_NOTES)]:
                ET.SubElement(item, "description", {NS + "format": "markdown", XML_LANG: language}).text = text
    ET.ElementTree(root).write(path)


def item_bytes(path):
    # Fixture text contains no literal item tags.
    return re.findall(rb"<item(?:\s[^>]*)?>.*?</item>", path.read_bytes(), re.DOTALL)


def write_archive(path, executable, node, plist=None):
    contents = "Vibe Usage.app/Contents"
    with zipfile.ZipFile(path, "w") as archive:
        archive.write(executable, f"{contents}/MacOS/VibeUsage")
        archive.write(node, f"{contents}/Helpers/node")
        if plist is not None:
            archive.writestr(f"{contents}/Info.plist", plist)


class AppcastTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = tempfile.TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        root = Path(temp.name)
        cls.arm64 = root / "arm64"
        cls.x86_64 = root / "x86_64"
        cls.universal = root / "universal"
        for binary in (cls.arm64, cls.x86_64):
            subprocess.run(["clang", "-arch", binary.name, "-mmacosx-version-min=14.0",
                            "-x", "c", "-", "-o", binary], input="int main(void) { return 0; }\n",
                           text=True, check=True)
        subprocess.run(["lipo", "-create", cls.arm64, cls.x86_64, "-output", cls.universal], check=True)

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.stable = self.root / "appcast.xml"
        self.preview = self.root / "preview-appcast.xml"
        self.output = self.root / "candidate.xml"
        self.notes = self.root / "reviewed notes.md"
        self.notes.write_text(REVIEWED_NOTES, encoding="utf-8")
        self.archive = self.root / "VibeUsage.zip"
        self.archive.write_bytes(b"ZIP")
        self.stable_items = [(49, None), (40, None)]
        self.preview_items = [(50, "preview")] + self.stable_items
        feed(self.stable, self.stable_items)
        feed(self.preview, self.preview_items)
        feed(self.output, [(51, "preview")] + self.preview_items, notes_build=51)

    def validate(self, mode="preview", build=51):
        result = subprocess.run([
            sys.executable, "-B", str(SCRIPTS / "validate-appcast.py"), mode, str(self.stable),
            str(self.preview), str(self.output), str(self.archive), str(build), f"1.{build}", f"v1.{build}",
        ], capture_output=True, text=True)
        if result.stderr:
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(result.stderr.startswith("ERROR:"), result.stderr)
        return result

    def test_preview_then_stable(self):
        original = self.stable.read_bytes()
        result = self.validate()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.stable.read_bytes(), original)
        feed(self.output, [(51, None)] + self.stable_items, notes_build=51)
        result = self.validate("stable")
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_new_item_requires_two_nonempty_markdown_descriptions(self):
        for change in ("missing", "duplicate", "empty", "wrong language", "plain text"):
            with self.subTest(change=change):
                feed(self.output, [(51, "preview")] + self.preview_items, notes_build=51)
                tree = ET.parse(self.output)
                item = tree.find("./channel/item")
                english = item.findall("description")[1]
                if change == "missing":
                    item.remove(english)
                elif change == "duplicate":
                    item.append(english)
                elif change == "empty":
                    english.text = " \n "
                elif change == "wrong language":
                    english.set(XML_LANG, "zh-Hans")
                else:
                    english.set(NS + "format", "plain-text")
                tree.write(self.output)
                self.assertIn("exactly one non-empty Markdown description", self.validate().stderr)

    def test_rejects_html_and_notes_links_on_new_and_old_items(self):
        for path, index in ((self.output, 0), (self.output, 1), (self.preview, 0)):
            for kind in ("releaseNotesLink", "html", "implicit HTML", "raw HTML", "XML child"):
                with self.subTest(feed=path.name, item=index, kind=kind):
                    feed(self.preview, self.preview_items)
                    feed(self.output, [(51, "preview")] + self.preview_items, notes_build=51)
                    tree = ET.parse(path)
                    item = tree.findall("./channel/item")[index]
                    description = item.find("description")
                    if description is None:
                        description = ET.SubElement(item, "description", {NS + "format": "markdown"})
                        description.text = "Notes"
                    if kind == "releaseNotesLink":
                        ET.SubElement(item, NS + kind).text = "https://example.invalid/notes.html"
                    elif kind == "html":
                        description.set(NS + "format", "html")
                    elif kind == "implicit HTML":
                        del description.attrib[NS + "format"]
                    elif kind == "raw HTML":
                        description.text = "<p>HTML in Markdown</p>"
                    else:
                        ET.SubElement(description, "p").text = "HTML"
                    tree.write(path)
                    self.assertIn(kind if kind == "releaseNotesLink" else "HTML release notes", self.validate().stderr)

    def test_reviewed_file_validation_and_chinese_extraction(self):
        command = [sys.executable, str(SCRIPTS / "release_notes.py"), str(self.notes)]
        for encoding in ("utf-8", "utf-8-sig"):
            with self.subTest(encoding=encoding):
                self.notes.write_text(REVIEWED_NOTES, encoding=encoding)
                result = subprocess.run(command, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, ZH_NOTES + "\n")

        for source in (EN_NOTES, "preamble\n" + REVIEWED_NOTES, REVIEWED_NOTES + "\n## en\n",
                       REVIEWED_NOTES.replace(EN_NOTES, " "), REVIEWED_NOTES.replace(ZH_NOTES, "<b>HTML</b>")):
            with self.subTest(source=source):
                self.notes.write_text(source, encoding="utf-8")
                result = subprocess.run(command, capture_output=True, text=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertTrue(result.stderr.startswith("ERROR:"), result.stderr)
                self.assertEqual(result.stdout, "")

    def test_reviewed_file_rejects_markdown_images_in_either_language(self):
        for language, body in (("zh-Hans", ZH_NOTES), ("en", EN_NOTES)):
            with self.subTest(language=language):
                self.notes.write_text(
                    REVIEWED_NOTES.replace(body, "![Screenshot](https://example.invalid/screenshot.png)"),
                    encoding="utf-8",
                )
                result = subprocess.run(
                    [sys.executable, str(SCRIPTS / "release_notes.py"), str(self.notes)],
                    capture_output=True, text=True,
                )
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"{language} release notes must use Markdown without images", result.stderr)
                self.assertEqual(result.stdout, "")

    def test_app_declares_english_development_region_and_both_localizations(self):
        plist = plistlib.loads((SCRIPTS.parent / "VibeUsage/Info.plist").read_bytes())
        self.assertEqual(plist["CFBundleDevelopmentRegion"], "en")
        self.assertLessEqual({"en", "zh-Hans"}, set(plist["CFBundleLocalizations"]))

    def test_embedding_preserves_old_items_and_round_trips_notes(self):
        fixture = (b"<description xml:lang='en' sparkle:format='markdown'>"
                   b"<![CDATA[Historical & untouched: releases/latest/download/]]></description>"
                   b"<!-- preserve this and the original spacing -->")
        self.preview.write_bytes(self.preview.read_bytes().replace(b"<item>", b"<item>\n  " + fixture, 1))
        retained = item_bytes(self.preview)
        feed(self.output, [(51, "preview")] + self.preview_items)
        old_version = b"<sparkle:version>50</sparkle:version>"
        self.output.write_bytes(self.output.read_bytes().replace(old_version, fixture + old_version))
        result = subprocess.run([
            sys.executable, str(SCRIPTS / "rewrite-appcast-enclosures.py"), str(self.output), RELEASES.removesuffix("/download"),
        ], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        result = subprocess.run([
            sys.executable, str(SCRIPTS / "release_notes.py"), str(self.notes), "--embed",
            str(self.output), str(self.preview), "51",
        ], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(item_bytes(self.output)[1:], retained)
        self.assertEqual(item_bytes(self.preview), retained)
        descriptions = ET.parse(self.output).find("./channel/item").findall("description")
        self.assertEqual({d.get(XML_LANG): d.text for d in descriptions}, {"zh-Hans": ZH_NOTES, "en": EN_NOTES})
        result = self.validate()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_legacy_enclosure_repair_preserves_the_rest_of_the_item(self):
        old_url = f"{RELEASES}/v1.49/VibeUsage.zip".encode()
        legacy_url = f"{RELEASES.removesuffix('/download')}/latest/download/VibeUsage.zip".encode()
        for path in (self.stable, self.preview, self.output):
            data = path.read_bytes().replace(b'<enclosure url="' + old_url, b"<enclosure url = '" + legacy_url)
            data = data.replace(legacy_url + b'"', legacy_url + b"'")
            path.write_bytes(data)
        expected = [block.replace(legacy_url, old_url) for block in item_bytes(self.preview)]
        candidate = ET.parse(self.output)
        first = candidate.find("./channel/item")
        for description in first.findall("description"):
            first.remove(description)
        candidate.write(self.output)
        subprocess.run([
            sys.executable, str(SCRIPTS / "rewrite-appcast-enclosures.py"), str(self.output), RELEASES.removesuffix("/download"),
        ], capture_output=True, check=True)
        subprocess.run([
            sys.executable, str(SCRIPTS / "release_notes.py"), str(self.notes), "--embed",
            str(self.output), str(self.preview), "51",
        ], capture_output=True, check=True)
        self.assertEqual(item_bytes(self.output)[1:], expected)
        result = self.validate()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_bad_or_missing_channel(self):
        for mode, marker in [("preview", None), ("preview", "beta"), ("stable", "preview")]:
            with self.subTest(mode=mode, marker=marker):
                feed(self.output, [(51, marker)] + (self.stable_items if mode == "stable" else self.preview_items))
                self.assertIn("channel", self.validate(mode).stderr)

    def test_reused_preview_number_even_on_stable(self):
        feed(self.output, [(50, None)] + self.stable_items)
        self.assertIn("build 50", self.validate("stable", 50).stderr)

    def test_missing_bridge_or_latest_stable(self):
        for missing in [40, 49]:
            feed(self.output, [(51, "preview")] + [x for x in self.preview_items if x[0] != missing], notes_build=51)
            self.assertIn(str(missing), self.validate().stderr)

    def test_corrupt_enclosure_minimum_or_bridge(self):
        for build, field, value in [(40, NS + "edSignature", base64.b64encode(bytes(64)).decode()), (40, "url", "wrong"),
                                    (51, "length", "4"), (51, "url", "wrong"),
                                    (51, NS + "minimumUpdateVersion", "26")]:
            with self.subTest(build=build, field=field):
                feed(self.output, [(51, "preview")] + self.preview_items)
                tree = ET.parse(self.output)
                item = next(i for i in tree.iter("item") if i.findtext(NS + "version") == str(build))
                if field == NS + "minimumUpdateVersion":
                    item.find(field).text = value
                else:
                    item.find("enclosure").set(field, value)
                tree.write(self.output)
                self.assertIn(str(build), self.validate().stderr)

    def test_wrong_seed_and_duplicate(self):
        for rows in [[(50, None)] + self.stable_items, self.preview_items + [(50, "preview")]]:
            feed(self.preview, rows)
            self.assertIn("50", self.validate().stderr)

    def test_old_unmarked_public_beta_cannot_seed_stable(self):
        feed(self.stable, [(48, None), (47, None), (40, None)])
        self.assertIn("48", self.validate("stable").stderr)

    def test_zip_requires_universal_app_and_node(self):
        command = [sys.executable, "-B", str(SCRIPTS / "validate-appcast.py"), "--check-archive", str(self.archive)]
        write_archive(self.archive, self.universal, self.universal)
        result = subprocess.run(command, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)

        for binary, missing in [(self.arm64, "x86_64"), (self.x86_64, "arm64")]:
            for app, node, entry in [(binary, self.universal, "MacOS/VibeUsage"),
                                     (self.universal, binary, "Helpers/node")]:
                with self.subTest(entry=entry, architecture=binary.name):
                    write_archive(self.archive, app, node)
                    result = subprocess.run(command, capture_output=True, text=True)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f"{entry} is missing {missing}", result.stderr)

    def test_generator_rejects_thin_zip_before_signing_or_writing(self):
        dist = self.prepare_release()
        stable = dist / self.stable.name
        preview = dist / self.preview.name
        shutil.copyfile(self.stable, stable)
        shutil.copyfile(self.preview, preview)

        # The fixture has no Sparkle tools, so the architecture error must come first.
        for mode, executable, node, entry in [
            ("--stable", self.arm64, self.universal, "MacOS/VibeUsage"),
            ("--preview", self.universal, self.arm64, "Helpers/node"),
        ]:
            with self.subTest(mode=mode):
                result = self.generate(51, mode, executable=executable, node=node)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"{entry} is missing x86_64", result.stderr)
                self.assertEqual(stable.read_bytes(), self.stable.read_bytes())
                self.assertEqual(preview.read_bytes(), self.preview.read_bytes())

    def test_stable_generator_requires_notes_and_leaves_dist_unchanged(self):
        dist = self.prepare_release()
        original = {path.name: path.read_bytes() for path in (self.stable, self.preview, self.archive)}
        for name, content in original.items():
            (dist / name).write_bytes(content)

        result = subprocess.run([self.root / "scripts/generate-appcast.sh", "--stable"], cwd=self.root,
                                capture_output=True, text=True)

        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        self.assertIn("--notes-file", result.stderr)
        self.assertCountEqual((path.name for path in dist.iterdir()), original)
        self.assertEqual({name: (dist / name).read_bytes() for name in original}, original)

    def test_version_gate_sees_withdrawn_tag_on_other_branch(self):
        # A withdrawn preview no longer appears in either feed.
        plist = self.root / "VibeUsage/Info.plist"
        model = self.root / "VibeUsage/Models/AppConfig.swift"
        model.parent.mkdir(parents=True)
        model.write_text('static let version = "1.0"\n')
        scripts = self.root / "scripts"
        scripts.mkdir()
        shutil.copy2(SCRIPTS / "check-version.sh", scripts)

        def git(*args):
            subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                            "-c", "commit.gpgsign=false", *args], cwd=self.root, check=True, capture_output=True)

        def commit_build(build):
            plist.write_bytes(plistlib.dumps(dict(CFBundleShortVersionString="1.0", CFBundleVersion=str(build))))
            git("add", "VibeUsage")
            git("commit", "-m", str(build))

        git("init", "-b", "stable")
        commit_build(49)
        git("tag", "v1.0")
        git("checkout", "-b", "preview")
        commit_build(51)
        git("tag", "v1.1-preview")
        git("checkout", "stable")
        commit_build(50)
        result = subprocess.run([scripts / "check-version.sh"], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("v1.1-preview", result.stderr)

    def prepare_release(self):
        scripts = self.root / "scripts"
        scripts.mkdir()
        for name in ["generate-appcast.sh", "check-version.sh", "validate-appcast.py",
                     "rewrite-appcast-enclosures.py", "release_notes.py"]:
            shutil.copy2(SCRIPTS / name, scripts)
        dist = self.root / "dist"
        dist.mkdir()
        (self.root / "VibeUsage/Models").mkdir(parents=True)
        return dist

    def generate(self, build, mode, *, executable=None, node=None):
        version = f"1.{build}"
        plist = plistlib.dumps(dict(
            CFBundleIdentifier="test.channel.fixture", CFBundlePackageType="APPL", CFBundleExecutable="VibeUsage",
            CFBundleVersion=str(build), CFBundleShortVersionString=version, SUPublicEDKey=TEST_PUBLIC_KEY,
            SUFeedURL="https://example.invalid/appcast.xml", LSMinimumSystemVersion="14.0",
        ))
        (self.root / "VibeUsage/Info.plist").write_bytes(plist)
        (self.root / "VibeUsage/Models/AppConfig.swift").write_text(f'static let version = "{version}"\n')
        write_archive(self.root / "dist/VibeUsage.zip", executable or self.universal, node or self.universal, plist)
        return subprocess.run([self.root / "scripts/generate-appcast.sh", mode, "--notes-file", self.notes], cwd=self.root,
                              env={"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(self.root),
                                   "CFFIXED_USER_HOME": str(self.root)}, capture_output=True, text=True)

    def test_signed_release_sequence(self):
        if SPARKLE_BIN is None:
            self.skipTest("pass --sparkle-bin to include the real Sparkle generator and signer")
        # Run the shipping shell script with Sparkle's real CLI tools. The
        # wrappers pass RFC 8032 test vector 1 explicitly, bypassing Keychain.
        bin_dir = self.root / ".build/artifacts/sparkle/Sparkle/bin"
        bin_dir.mkdir(parents=True)
        key = self.root / "fixture-key"
        key.write_bytes(base64.b64encode(bytes.fromhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")))
        for name in ["generate_appcast", "sign_update"]:
            tool = SPARKLE_BIN / name
            self.assertTrue(tool.is_file(), f"Build the Swift package first or pass --sparkle-bin; missing {tool}")
            wrapper = bin_dir / name
            wrapper.write_text(f'#!/bin/sh\nexec {shlex.quote(str(tool))} --ed-key-file {shlex.quote(str(key))} "$@"\n')
            wrapper.chmod(0o755)
        dist = self.prepare_release()
        stable = dist / self.stable.name
        preview = dist / self.preview.name
        feed(stable, [(47, None), (40, None)])
        original = item_bytes(stable)

        first = self.generate(49, "--stable")
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        baseline = stable.read_bytes()
        self.assertEqual(baseline, preview.read_bytes())
        self.assertEqual(item_bytes(stable)[1:], original)
        stable_items = item_bytes(stable)
        beta = self.generate(50, "--preview")
        self.assertEqual(beta.returncode, 0, beta.stdout + beta.stderr)
        published = preview.read_bytes()
        self.assertNotEqual(published, baseline)
        self.assertEqual(stable.read_bytes(), baseline)
        self.assertEqual(item_bytes(preview)[1:], stable_items)
        self.assertEqual(ET.parse(preview).findtext("./channel/item/" + NS + "channel"), "preview")
        reused = self.generate(50, "--stable")
        self.assertNotEqual(reused.returncode, 0)
        self.assertEqual((stable.read_bytes(), preview.read_bytes()), (baseline, published))
        # A failed clobber deletes only the preview attachment. Restore its
        # previous bytes, then withdraw the beta using this stable baseline.
        preview.unlink()
        preview.write_bytes(published)
        self.assertEqual(preview.read_bytes(), published)
        preview.write_bytes(baseline)
        self.assertEqual(stable.read_bytes(), baseline)
        final = self.generate(51, "--stable")
        self.assertEqual(final.returncode, 0, final.stdout + final.stderr)
        self.assertEqual(stable.read_bytes(), preview.read_bytes())
        self.assertEqual(ET.parse(preview).findtext("./channel/item/" + NS + "version"), "51")
        self.assertEqual(item_bytes(stable)[1:], stable_items)


if __name__ == "__main__":
    SPARKLE_BIN = None
    if "--sparkle-bin" in sys.argv:
        index = sys.argv.index("--sparkle-bin")
        SPARKLE_BIN = Path(sys.argv[index + 1]).resolve()
        del sys.argv[index:index + 2]
    unittest.main()
