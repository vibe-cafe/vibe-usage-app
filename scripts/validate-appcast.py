"""Check the release ZIP or validate the candidate and print its new ZIP signature."""
import base64
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import xml.etree.ElementTree as ET
from zipfile import BadZipFile, ZipFile

from release_notes import HTML_MARKUP, LANGUAGES, NS, XML_LANG

RELEASES = "https://github.com/vibe-cafe/vibe-usage-app/releases"
BRIDGE_SIGNATURE = "S/YNKAMivfdgf1Tb3TSIa1pjlGzxT3rTX7IPhO1IObALGH+CSv0Xw9tNZefKdbj9UfjIyK/YmcEoqa4OgElwCw=="


def check_archive(path):
    contents = "Vibe Usage.app/Contents"
    with ZipFile(path) as archive, TemporaryDirectory() as temp:
        for entry in (f"{contents}/MacOS/VibeUsage", f"{contents}/Helpers/node"):
            try:
                binary = archive.extract(entry, temp)
            except KeyError:
                raise ValueError(f"VibeUsage.zip is missing {entry}") from None
            result = subprocess.run(["lipo", "-archs", binary], capture_output=True, text=True)
            if result.returncode != 0:
                raise ValueError(f"Cannot read the architectures of {entry} in VibeUsage.zip with lipo")
            missing = sorted({"arm64", "x86_64"} - set(result.stdout.split()))
            if missing:
                raise ValueError(f"{entry} is missing {', '.join(missing)} in VibeUsage.zip (rebuild with --universal)")


def read_feed(path, preview, *, seed=False):
    tree = ET.parse(path)
    if any(node.tag.rsplit("}", 1)[-1] == "releaseNotesLink" for node in tree.iter()):
        raise ValueError(f"{path}: releaseNotesLink is forbidden")
    items = {}
    for item in tree.findall("./channel/item"):
        build = int(item.findtext(NS + "version", ""))
        for description in item.iter("description"):
            # Sparkle falls back to HTML for an omitted or unrecognized format.
            notes_format = description.get(NS + "format", "").lower()
            if (notes_format not in ("plain-text", "markdown") or len(description)
                    or (notes_format == "markdown" and HTML_MARKUP.search(description.text or ""))):
                raise ValueError(f"{path}: HTML release notes are forbidden on build {build}")
        marker = item.findtext(NS + "channel")
        if build in items:
            raise ValueError(f"{path}: duplicate build {build}")
        if marker is not None and not (preview and marker == "preview"):
            raise ValueError(f"{path}: wrong channel for build {build}")
        if build == 48:
            raise ValueError(f"{path}: build 48 was a separate, unmarked prerelease")
        if build > 40 and item.findtext(NS + "minimumUpdateVersion") != "25":
            raise ValueError(f"{path}: build {build} needs minimumUpdateVersion 25")
        enc = item.find("enclosure")
        if enc is None:
            raise ValueError(f"{path}: missing enclosure on build {build}")
        # The existing enclosure rewriter converts legacy seed aliases in the candidate.
        if seed and enc.get("url") == f"{RELEASES}/latest/download/VibeUsage.zip":
            short = item.findtext(NS + "shortVersionString")
            enc.set("url", f"{RELEASES}/download/v{short}/VibeUsage.zip")
        url = enc.get("url", "")
        if not (url.startswith(f"{RELEASES}/download/") and url.endswith("/VibeUsage.zip")):
            raise ValueError(f"{path}: build {build} needs a per-tag ZIP URL")
        if len(base64.b64decode(enc.get(NS + "edSignature", ""), validate=True)) != 64 or int(enc.get("length", 0)) <= 0:
            raise ValueError(f"{path}: invalid signature or size on build {build}")
        if build == 40 and (marker is not None or item.find(NS + "minimumUpdateVersion") is not None
                            or url != f"{RELEASES}/download/v0.7.4/VibeUsage.zip"
                            or enc.get(NS + "edSignature") != BRIDGE_SIGNATURE or enc.get("length") != "8473778"):
            raise ValueError(f"{path}: changed 0.7.4 bridge (build 40)")
        items[build] = item
    if 40 not in items:
        raise ValueError(f"{path}: missing 0.7.4 bridge (build 40)")
    return items


def canonical(item):
    return ET.canonicalize(ET.tostring(item, encoding="unicode"), strip_text=True)


def check_retained(expected, actual):
    for build, item in actual.items():
        if build not in expected:
            raise ValueError(f"unexpected or missing historical build {build}")
        if canonical(expected[build]) != canonical(item):
            raise ValueError(f"historical build {build} changed")


def validate(mode, stable_path, preview_path, candidate_path, zip_path, build, version, tag):
    stable = read_feed(stable_path, False, seed=True)
    preview = mode == "preview"
    # Only the initial v0.8.1 stable seed predates the second attachment.
    if not preview and max(stable) == 47 and not Path(preview_path).exists():
        both = stable
    else:
        both = read_feed(preview_path, True, seed=True)
        unmarked = {n: i for n, i in both.items() if i.find(NS + "channel") is None}
        check_retained(stable, unmarked)
        if max(stable) not in unmarked:
            raise ValueError(f"preview seed is missing latest stable build {max(stable)}")
    if build <= max(both):
        raise ValueError(f"build {build} must exceed both published feeds (highest {max(both)})")
    candidate = read_feed(candidate_path, preview)
    new = candidate.pop(build, None)
    if new is None or new.findtext(NS + "channel") != ("preview" if preview else None):
        raise ValueError(f"missing build {build} or incorrect channel")
    if new.findtext(NS + "shortVersionString") != version:
        raise ValueError(f"build {build} does not match version {version}")
    descriptions = new.findall("description")
    if (len(descriptions) != len(LANGUAGES)
            or {description.get(XML_LANG) for description in descriptions} != set(LANGUAGES)
            or any(description.get(NS + "format") != "markdown" or not (description.text or "").strip()
                   for description in descriptions)):
        raise ValueError(f"build {build} needs exactly one non-empty Markdown description for each of zh-Hans and en")
    enc = new.find("enclosure")
    if enc.get("url") != f"{RELEASES}/download/{tag}/VibeUsage.zip" or int(enc.get("length")) != Path(zip_path).stat().st_size:
        raise ValueError(f"build {build} has the wrong ZIP URL or length")
    if preview and max(stable) not in candidate:
        raise ValueError(f"preview lost latest stable build {max(stable)}")
    check_retained(both if preview else stable, candidate)
    return enc.get(NS + "edSignature")


if __name__ == "__main__":
    try:
        if sys.argv[1:2] == ["--check-archive"]:
            _, archive = sys.argv[1:]
            check_archive(archive)
        else:
            mode, stable, preview, candidate, archive, number, version, tag = sys.argv[1:]
            if mode not in ("stable", "preview"):
                raise ValueError("mode must be stable or preview")
            print(validate(mode, stable, preview, candidate, archive, int(number), version, tag))
    except (BadZipFile, ET.ParseError, OSError, ValueError) as error:
        sys.exit(f"ERROR: {error}")
