#!/usr/bin/env python3
"""Writes the short descriptions of the PHP manual for the editor.

Usage: python3 -I Tools/php-manual.py <checkout of github.com/php/doc-en>   (run from the repository root)

One line for each page and each further name on it: the page on php.net, a tab, the description. Sorted by bytes, the application searches the file.
"""
import html
import pathlib
import re
import sys

OUTPUT = pathlib.Path("Resources/PHPManual/descriptions.txt")
ALIAS = "Alias of"


def entities(root):
    found = {"Alias": ALIAS}
    for file in root.glob("*.ent"):
        for name, value in re.findall(r"<!ENTITY\s+([\w.-]+)\s+(?:'([^']*)'|\"[^\"]*\")", file.read_text("utf-8")):
            found.setdefault(name, value)
    return found


def plain(text, known):
    # Entities may stand in each other.
    for _ in range(3):
        text = re.sub(r"&([A-Za-z][\w.-]*);", lambda m: known.get(m[1]) or m[0], text)
    text = re.sub(r"&(null|true|false|string|array|integer|float|boolean|object|resource|callable|iterable|php);", r"\1", text)
    text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
    text = re.sub(r"<(function|methodname)[^>]*>([^<()]*)</\1>", r"\2()", text)
    text = html.unescape(re.sub(r"</?[a-zA-Z][^>]*>", "", text))
    return " ".join(text.split())


def page_of(name):
    """The page a function or method of this name would have, `PHPManual.page` asks for it."""
    owner, _, member = name.strip().lstrip("\\").lower().rpartition("::")
    name = owner + "." + member.lstrip("_") if owner else "function." + member
    return re.sub(r"[\\_]", "-", name)


def main():
    root = pathlib.Path(sys.argv[1])
    known, lines, others, unknown = entities(root), {}, {}, set()
    for file in sorted(root.glob("reference/**/*.xml")) + sorted(root.glob("language/predefined/**/*.xml")):
        for entry in re.findall(r"<refentry\b.*?</refentry>", file.read_text("utf-8"), flags=re.S):
            page = re.search(r"""<refentry\b[^>]*xml:id=["']([^"']+)["']""", entry)
            purpose = re.search(r"<refpurpose>(.*?)</refpurpose>", entry, flags=re.S)
            if not page or not purpose:
                continue
            text = plain(purpose[1], known)
            unknown.update(re.findall(r"&[\w.-]+;", text))
            if text:
                lines[page[1].lower()] = text
                # One page may describe a method and the function of the same work.
                names = re.findall(r"<refname>(.*?)</refname>", entry, flags=re.S)
                for synopsis in re.findall(r"<methodsynopsis.*?</methodsynopsis>", entry, flags=re.S):
                    names += re.findall(r"<methodname>(.*?)</methodname>", synopsis, flags=re.S)
                for name in names:
                    if re.fullmatch(r"[\w\\:]+", name.strip()):
                        others.setdefault(page_of(name), text)
    if unknown:
        sys.exit("Unknown entities: " + ", ".join(sorted(unknown)))
    lines = others | lines
    OUTPUT.write_text("".join(f"{page}\t{lines[page]}\n" for page in sorted(lines, key=str.encode)), "utf-8")
    print(f"{len(lines)} descriptions, {OUTPUT.stat().st_size} bytes")


main()
