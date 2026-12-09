#!/usr/bin/env python3
"""Generate iOS Localizable.strings from the AEmulator Plus Android string resources.

Usage: python3 scripts/gen_strings.py <path-to-AEmulator-Plus-checkout> [output-dir]

The Android app keeps every user-visible string in res/values*/strings*.xml.
The iOS port reuses those files verbatim: this script converts the Android
format specifiers (%1$s, %1$d, ...) to their Foundation equivalents and writes
one <lang>.lproj/Localizable.strings per Android locale qualifier.
"""
import os
import re
import sys
import xml.etree.ElementTree as ET

# Android resource qualifier -> iOS .lproj directory name.
LOCALES = {
    "values": "en",
    "values-ru": "ru",
    "values-uk": "uk",
    "values-de": "de",
    "values-fr": "fr",
    "values-es": "es",
    "values-pt-rBR": "pt-BR",
    "values-pt-rPT": "pt-PT",
    "values-it": "it",
    "values-pl": "pl",
    "values-tr": "tr",
    "values-ar": "ar",
    "values-fa": "fa",
    "values-hi": "hi",
    "values-in": "id",
    "values-ms": "ms",
    "values-vi": "vi",
    "values-th": "th",
    "values-zh-rCN": "zh-Hans",
    "values-zh-rTW": "zh-Hant",
    "values-ja": "ja",
    "values-ko": "ko",
    "values-fil": "fil",
    "values-ur": "ur",
    "values-be": "be",
    "values-bg": "bg",
    "values-cs": "cs",
    "values-da": "da",
    "values-el": "el",
    "values-et": "et",
    "values-fi": "fi",
    "values-hr": "hr",
    "values-hu": "hu",
    "values-is": "is",
    "values-ka": "ka",
    "values-kk": "kk",
    "values-ky": "ky",
    "values-lt": "lt",
    "values-lv": "lv",
    "values-mk": "mk",
    "values-nb": "nb",
    "values-nl": "nl",
    "values-ro": "ro",
    "values-sk": "sk",
    "values-sl": "sl",
    "values-sq": "sq",
    "values-sr": "sr",
    "values-sv": "sv",
    "values-tg": "tg",
    "values-tk": "tk",
    "values-uz": "uz",
    "values-az": "az",
    "values-bn": "bn",
    "values-bs": "bs",
    "values-ga": "ga",
    "values-hy": "hy",
    "values-iw": "he",
    "values-my": "my",
}

ENTITIES = {
    "&amp;": "&",
    "&lt;": "<",
    "&gt;": ">",
    "&quot;": '"',
    "&apos;": "'",
    "&#39;": "'",
    "&nbsp;": "\u00a0",
}


def decode_android(text: str) -> str:
    for entity, value in ENTITIES.items():
        text = text.replace(entity, value)
    out = []
    i = 0
    while i < len(text):
        ch = text[i]
        if ch == "\\" and i + 1 < len(text):
            nxt = text[i + 1]
            mapping = {"n": "\n", "t": "\t", "'": "'", '"': '"', "\\": "\\", "u": None}
            if nxt == "u" and i + 5 < len(text):
                try:
                    out.append(chr(int(text[i + 2:i + 6], 16)))
                    i += 6
                    continue
                except ValueError:
                    pass
            if nxt in mapping and mapping[nxt] is not None:
                out.append(mapping[nxt])
                i += 2
                continue
            out.append(ch)
            i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def convert_format(text: str) -> str:
    """Android printf placeholders -> Foundation placeholders."""
    def repl(match):
        positional, spec = match.group(1), match.group(2)
        if spec == "s":
            conv = "@"
        elif spec == "d":
            conv = "ld"
        elif spec in ("f", "g", "e"):
            conv = spec
        elif spec in ("x", "X", "o", "c"):
            conv = spec
        else:
            conv = spec
        prefix = "%" + positional + "$" if positional else "%"
        return prefix + conv
    return re.sub(r"%(?:(\d+)\$)?([a-zA-Z])", repl, text)


def escape_strings(text: str) -> str:
    return text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t")


def parse_file(path):
    entries = {}
    try:
        tree = ET.parse(path)
    except ET.ParseError as exc:
        print(f"warning: cannot parse {path}: {exc}", file=sys.stderr)
        return entries
    for node in tree.getroot():
        if node.tag.endswith("plurals"):
            name = node.attrib.get("name")
            if not name:
                continue
            for item in node:
                quantity = item.attrib.get("quantity", "other")
                raw = "".join(item.itertext())
                entries[f"{name}_{quantity}"] = convert_format(decode_android(raw))
            continue
        if not node.tag.endswith("string"):
            continue
        name = node.attrib.get("name")
        if not name or node.attrib.get("translatable") == "false":
            continue
        raw = "".join(node.itertext())
        entries[name] = convert_format(decode_android(raw))
    return entries


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    src = os.path.abspath(sys.argv[1])
    out = os.path.abspath(sys.argv[2]) if len(sys.argv) > 2 else os.path.join(
        os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "ios", "AEmulatorPlus", "Resources")
    res = os.path.join(src, "app", "src", "main", "res")
    if not os.path.isdir(res):
        print(f"error: {res} not found", file=sys.stderr)
        return 2

    merged = {}
    for qualifier, lang in LOCALES.items():
        folder = os.path.join(res, qualifier)
        if not os.path.isdir(folder):
            continue
        strings = {}
        for name in sorted(os.listdir(folder)):
            if name.startswith("strings") and name.endswith(".xml"):
                strings.update(parse_file(os.path.join(folder, name)))
        if strings:
            merged[lang] = strings

    base = merged.get("en", {})
    total = 0
    for lang, strings in sorted(merged.items()):
        # keep locale files complete: fall back to English for untranslated keys
        data = dict(base)
        data.update(strings)
        folder = os.path.join(out, f"{lang}.lproj")
        os.makedirs(folder, exist_ok=True)
        path = os.path.join(folder, "Localizable.strings")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write("/* Generated by scripts/gen_strings.py from the AEmulator Plus Android resources. */\n\n")
            for key in sorted(data):
                fh.write(f'"{key}" = "{escape_strings(data[key])}";\n')
        total += 1
    print(f"wrote {total} locales, {len(base)} keys each -> {out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
