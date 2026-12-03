"""Extract the reviewed Chinese release body or embed both sections in an appcast."""
import argparse
from pathlib import Path
import re
import sys
import xml.etree.ElementTree as ET
from xml.parsers import expat
from xml.sax.saxutils import escape


SPARKLE_URI = "http://www.andymatuschak.org/xml-namespaces/sparkle"
NS = "{" + SPARKLE_URI + "}"
LANGUAGES = ("zh-Hans", "en")
XML_LANG = "{http://www.w3.org/XML/1998/namespace}lang"
HTML_MARKUP = re.compile(r"<!--|<![A-Za-z]|</?[A-Za-z][A-Za-z0-9-]*(?=\s|/?>)[^<>]*>")
ENCLOSURE_TAG = re.compile(rb"""<enclosure(?:[^'"<>]|"[^"]*"|'[^']*')*>""")
XML_ATTRIBUTE = re.compile(rb"""([^\s=]+)\s*=\s*("[^"]*"|'[^']*')""")


def read_notes(path):
    lines = path.read_text(encoding="utf-8-sig").split("\n")
    chinese, english = ("## " + language for language in LANGUAGES)
    if lines[0] != chinese or lines.count(chinese) != 1 or lines.count(english) != 1:
        raise ValueError("release notes must begin with one '## zh-Hans' section followed by one '## en' section")

    split = lines.index(english)
    notes = [("\n".join(section)).strip("\n") for section in (lines[1:split], lines[split + 1:])]
    for language, body in zip(LANGUAGES, notes):
        if not body.strip():
            raise ValueError(f"{language} release notes are empty")
        if HTML_MARKUP.search(body):
            raise ValueError(f"{language} release notes must use Markdown without raw HTML")
        if "![" in body:
            raise ValueError(f"{language} release notes must use Markdown without images")
    return dict(zip(LANGUAGES, notes))


def item_ranges(source):
    """Find whole item byte ranges and enclosure offsets without rewriting XML."""
    parser = expat.ParserCreate(namespace_separator=" ")
    path = []
    items = []
    item_start = None
    enclosure = None

    def start(tag, _attrs):
        nonlocal item_start, enclosure
        path.append(tag)
        if path == ["rss", "channel", "item"]:
            item_start = parser.CurrentByteIndex
            enclosure = None
        elif path == ["rss", "channel", "item", "enclosure"] and enclosure is None:
            enclosure = parser.CurrentByteIndex

    def end(_tag):
        if path == ["rss", "channel", "item"]:
            close = source.index(b">", parser.CurrentByteIndex) + 1
            items.append((item_start, close, enclosure))
        path.pop()

    parser.StartElementHandler = start
    parser.EndElementHandler = end
    parser.Parse(source, True)
    return items


def replace_enclosure_url(source, offset, url):
    # Edit only the URL's quoted value, including for nonstandard attribute spacing.
    tag = ENCLOSURE_TAG.match(source, offset)
    if tag is not None:
        for attr in XML_ATTRIBUTE.finditer(source, offset + len(b"<enclosure"), tag.end() - 1):
            if attr[1] == b"url":
                start, end = attr.span(2)
                escaped = escape(url, {'"': "&quot;", "'": "&apos;"}).encode("utf-8")
                return source[:start + 1] + escaped + source[end - 1:]
    raise ValueError("cannot find the legacy enclosure URL in the seed")


def embed_notes(candidate_path, seed_path, build, notes):
    candidate = ET.parse(candidate_path).findall("./channel/item")
    new_items = [item for item in candidate if int(item.findtext(NS + "version", "")) == build]
    if len(new_items) != 1:
        raise ValueError(f"expected one item for new build {build}")
    new_item = new_items[0]
    if new_item.findall("description"):
        raise ValueError(f"new build {build} already contains a description")
    for language, body in notes.items():
        ET.SubElement(new_item, "description", {NS + "format": "markdown", XML_LANG: language}).text = body

    retained = {int(item.findtext(NS + "version", "")): item for item in candidate if item is not new_item}
    if len(retained) != len(candidate) - 1:
        raise ValueError("duplicate historical build in generated feed")

    # Use the seed as the XML envelope so retained items keep their exact
    # whitespace, comments, CDATA, entity spellings and namespace bindings.
    # Sparkle still decides which historical items to retain.
    source = seed_path.read_bytes()
    seed_items = ET.fromstring(source).findall("./channel/item")
    ranges = item_ranges(source)
    if not ranges or len(ranges) != len(seed_items):
        raise ValueError("expected a seed with historical items")
    position = ranges[0][0]
    prefix = source[:position].rstrip(b" \t\r\n")
    separator = source[len(prefix):position] or b"\n"
    ET.register_namespace("sparkle", SPARKLE_URI)
    new_item.tail = None
    chunks = [prefix, separator, ET.tostring(new_item, encoding="utf-8"), separator]
    for item, (start, end, enclosure) in zip(seed_items, ranges):
        chunks.append(source[position:start])
        position = end
        old_build = int(item.findtext(NS + "version", ""))
        if old_build == build:
            raise ValueError(f"new build {build} is already in the seed")
        rewritten = retained.pop(old_build, None)
        if rewritten is None:
            continue
        block = source[start:end]
        if enclosure is not None and "releases/latest/download/" in item.find("enclosure").get("url", ""):
            block = replace_enclosure_url(block, enclosure - start, rewritten.find("enclosure").get("url", ""))
        chunks.append(block)
    if retained:
        raise ValueError(f"unexpected historical builds in generated feed: {sorted(retained)}")
    chunks.append(source[position:])
    candidate_path.write_bytes(b"".join(chunks))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("notes", type=Path)
    parser.add_argument("--embed", nargs=3, metavar=("CANDIDATE", "SEED", "BUILD"))
    args = parser.parse_args()
    try:
        notes = read_notes(args.notes)
        if args.embed:
            candidate, seed, build = args.embed
            embed_notes(Path(candidate), Path(seed), int(build), notes)
        else:
            print(notes["zh-Hans"])
    except (OSError, ValueError, ET.ParseError, expat.ExpatError) as error:
        sys.exit(f"ERROR: {error}")


if __name__ == "__main__":
    main()
