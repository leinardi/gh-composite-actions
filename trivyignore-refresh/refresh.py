#!/usr/bin/env python3
#
# MIT License
#
# Copyright (c) 2026 Roberto Leinardi
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.#
# The planning half of trivyignore-refresh: reads a Trivy ignore file and, once an entry is due
# (it expires within WINDOW days, or already has), rewrites the file from fresh Trivy reports of the
# images the gate scans:
#
#   refresh.py check FILE TODAY WINDOW
#       Lists the due entries; exit 0 with "due=<n>" on stdout, 1 on an entry whose expired_at is
#       missing or not a real YYYY-MM-DD date, 2 on a file it cannot read safely.
#   refresh.py apply FILE TODAY WINDOW EXTEND OUT SUMMARY REPORT...
#       Writes the refreshed file to OUT and a Markdown account to SUMMARY. A vulnerability entry
#       whose id no report carries is dropped; one still found keeps only the paths it was found
#       in, and a due one gets expired_at TODAY + EXTEND days. Nothing is ever added: a finding no
#       entry covers is only listed in SUMMARY. Exit 1 when a due entry is not a vulnerability
#       (nothing here can verify it), 2 on a file it cannot read safely.
#   refresh.py body CURRENT SECTION OUT
#       Writes to OUT the pull request description CURRENT (- for stdin) with its generated
#       section (between the trivyignore-refresh markers) replaced by SECTION, every other line
#       kept, and prints changed or unchanged.
#
# The file is edited as text, so its comments, anchors and layout survive; only the YAML subset
# Trivy ignore files use is read (sections of block-sequence entries with plain or quoted scalars,
# block-sequence lists, block scalars, anchors and aliases), and anything else is refused (exit 2)
# rather than guessed at. Matching keeps on the safe side: a literal path matches a finding's
# target or package path exactly and a glob matches as Trivy's doublestar patterns do (without
# backtracking), an id also
# matches through a finding's vendor ids, a glob is never trimmed, and an entry whose id is found
# but at none of its paths is kept whole.

import datetime
import json
import re
import sys
import urllib.parse

SECTIONS = ("vulnerabilities", "misconfigurations", "secrets", "licenses")
SECTION_RE = re.compile(r"^(?P<key>[A-Za-z_]+):[ \t]*(?P<rest>.*?)[ \t]*$")
KEY_RE = re.compile(r"^(?P<key>[A-Za-z_][A-Za-z0-9_-]*):(?:[ \t]+(?P<value>.*?))?[ \t]*$")
ANCHOR_RE = re.compile(r"^&(?P<name>[^\s]+)(?:[ \t]+(?P<rest>.*))?$")
ALIAS_RE = re.compile(r"^\*(?P<name>[^\s]+)$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


class Unsafe(Exception):
    """The file uses YAML this script does not read; nothing is changed."""


def blank_or_comment(line):
    stripped = line.strip()
    return stripped == "" or stripped.startswith("#")


def indent_of(line):
    return len(line) - len(line.lstrip(" "))


def scalar(text):
    """A plain or quoted one-line scalar, without a trailing comment."""
    text = text.strip()
    if text[:1] == "'":
        parts, index = [], 1
        while True:
            end = text.find("'", index)
            if end < 0:
                raise Unsafe(f"unterminated quoted scalar: {text}")
            if text[end + 1 : end + 2] == "'":
                parts.append(text[index : end + 1])
                index = end + 2
                continue
            parts.append(text[index:end])
            break
        value, rest = "".join(parts), text[end + 1 :].strip()
    elif text[:1] == '"':
        end = text.find('"', 1)
        if end < 0:
            raise Unsafe(f"unterminated quoted scalar: {text}")
        value, rest = text[1:end], text[end + 1 :].strip()
        # An escape would need YAML's decoding to compare with Trivy's ids and paths.
        if "\\" in value:
            raise Unsafe(f"an escape in a double-quoted scalar: {text}")
    else:
        if text[:1] in ("[", "{", "|", ">", "&", "*", "!", "%", "@", "`"):
            raise Unsafe(f"not a plain scalar: {text}")
        value = re.sub(r"[ \t]+#.*$", "", text)
        # ": " would make the text a mapping in YAML, not a scalar.
        if re.search(r":([ \t]|$)", value):
            raise Unsafe(f"a plain scalar with ': ' in it: {text}")
        return value
    if rest and not rest.startswith("#"):
        raise Unsafe(f"text after a quoted scalar: {text}")
    return value


def is_glob(pattern):
    return any(char in pattern for char in "*?[{\\")


GLOB_LIMIT = 64
GLOB_DEPTH = 8


def parse_glob(pattern):
    """A path pattern as items: ("lit", char), ("star",), ("any",), ("sep",),
    ("class", negated, [(low, high)...]) or ("alt", [items...]). A backslash escapes the next
    character everywhere, inside classes and alternatives too."""
    length = len(pattern)

    def escaped(index):
        if index + 1 >= length:
            raise Unsafe(f"a trailing backslash in path {pattern}")
        return pattern[index + 1], index + 2

    def parse_class(index):
        index += 1
        negated = index < length and pattern[index] in ("!", "^")
        if negated:
            index += 1
        members = []
        while True:
            if index >= length:
                raise Unsafe(f"an unterminated class in path {pattern}")
            char = pattern[index]
            if char == "]":
                if not members:
                    raise Unsafe(f"an empty class in path {pattern}")
                return ("class", negated, members), index + 1
            low, index = escaped(index) if char == "\\" else (char, index + 1)
            high = low
            if index + 1 < length and pattern[index] == "-" and pattern[index + 1] != "]":
                index += 1
                if pattern[index] == "\\":
                    high, index = escaped(index)
                else:
                    high, index = pattern[index], index + 1
            members.append((low, high))

    def parse_sequence(index, depth):
        if depth > GLOB_DEPTH:
            raise Unsafe(f"alternatives nested deeper than {GLOB_DEPTH} in path {pattern}")
        items = []
        while index < length:
            char = pattern[index]
            if char == "\\":
                literal, index = escaped(index)
                # An escaped slash still separates segments, as in Trivy's matcher.
                items.append(("sep",) if literal == "/" else ("lit", literal))
            elif depth and char in ",}":
                return items, index
            elif char == "{":
                options, index = [], index + 1
                while True:
                    option, index = parse_sequence(index, depth + 1)
                    options.append(option)
                    if index >= length:
                        raise Unsafe(f"an unterminated alternative in path {pattern}")
                    index += 1
                    if pattern[index - 1] == "}":
                        break
                items.append(("alt", options))
            elif char == "[":
                item, index = parse_class(index)
                items.append(item)
            else:
                items.append({"*": ("star",), "?": ("any",), "/": ("sep",)}.get(char, ("lit", char)))
                index += 1
        if depth:
            raise Unsafe(f"an unterminated alternative in path {pattern}")
        return items, index

    return parse_sequence(0, 0)[0]


def expand(items):
    """The token sequences an item list stands for, alternatives expanded, at most GLOB_LIMIT."""
    results = [[]]
    for item in items:
        if item[0] != "alt":
            results = [result + [item] for result in results]
            continue
        expanded = []
        for option in item[1]:
            for tail in expand(option):
                for result in results:
                    expanded.append(result + tail)
                    if len(expanded) > GLOB_LIMIT:
                        raise Unsafe(f"a path expands to more than {GLOB_LIMIT} alternatives")
        results = expanded
    return results


def in_class(char, members):
    return any(low <= char <= high for low, high in members)


def segment_match(tokens, text):
    """Wildcard matching by dynamic programming: linear in the pattern times the text, never
    backtracking."""
    states = [False] * (len(tokens) + 1)
    states[0] = True
    for index, token in enumerate(tokens):
        if token == ("star",) and states[index]:
            states[index + 1] = True
    for char in text:
        following = [False] * (len(tokens) + 1)
        for index, token in enumerate(tokens):
            if not states[index]:
                continue
            kind = token[0]
            if kind == "star":
                following[index] = True
                following[index + 1] = True
            elif kind == "any" or (kind == "lit" and token[1] == char) or \
                    (kind == "class" and in_class(char, token[2]) != token[1]):
                following[index + 1] = True
        for index, token in enumerate(tokens):
            if token == ("star",) and following[index]:
                following[index + 1] = True
        states = following
    return states[len(tokens)]


def segments_of(tokens):
    """Split at separators; a segment that is exactly two stars is None (any segments)."""
    segments, current = [], []
    for token in tokens + [("sep",)]:
        if token != ("sep",):
            current.append(token)
            continue
        if current == [("star",), ("star",)]:
            segments.append(None)
        else:
            collapsed = []
            for item in current:
                if item == ("star",) and collapsed and collapsed[-1] == ("star",):
                    continue
                collapsed.append(item)
            segments.append(collapsed)
        current = []
    # A trailing slash after ** adds no segment: usr/**/ matches usr.
    if len(segments) >= 2 and segments[-1] == [] and segments[-2] is None:
        segments.pop()
    return segments


def glob_match(pattern, path):
    """Trivy's path patterns (doublestar): ** is any number of whole segments, * and ? stay inside
    one segment, [...] is a class and {a,b} an alternative."""
    for expanded in expand(parse_glob(pattern)):
        segments = path.split("/")
        tokens = segments_of(expanded)
        # reach[j]: the first i pattern parts can match the first j path segments.
        reach = [True] + [False] * len(segments)
        for token in tokens:
            following = [False] * (len(segments) + 1)
            for count in range(len(segments) + 1):
                if not reach[count]:
                    continue
                if token is None:
                    for rest in range(count, len(segments) + 1):
                        following[rest] = True
                    break
                if count < len(segments) and segment_match(token, segments[count]):
                    following[count + 1] = True
            reach = following
        if reach[len(segments)]:
            return True
    return False


class Field:
    """One key of an entry: its lines [start, end), its anchor and alias, its list items."""

    def __init__(self, key, start, end, anchor, alias, items, value):
        self.key, self.start, self.end = key, start, end
        self.anchor, self.alias, self.items, self.value = anchor, alias, items, value


class Entry:
    def __init__(self, section, start, item_line, end, fields):
        self.section, self.start, self.item_line, self.end = section, start, item_line, end
        self.fields = fields

    def field(self, key):
        return self.fields.get(key)


def parse_value(lines, key, key_line, first_value, body_start, body_end, field_indent):
    """A field's anchor, alias, list items and scalar value."""
    anchor = alias = value = None
    items = None
    rest = first_value or ""
    rest = re.sub(r"^#.*$", "", rest).strip()
    match = ANCHOR_RE.match(rest)
    if match:
        anchor = match.group("name")
        rest = (match.group("rest") or "").strip()
        rest = re.sub(r"^#.*$", "", rest).strip()
    match = ALIAS_RE.match(rest)
    if match:
        if anchor:
            raise Unsafe(f"line {key_line + 1}: an anchor on an alias")
        alias = match.group("name")
        if body_end > body_start and any(not blank_or_comment(l) for l in lines[body_start:body_end]):
            raise Unsafe(f"line {key_line + 1}: lines under an alias")
        return anchor, alias, items, value
    body = [l for l in lines[body_start:body_end] if not blank_or_comment(l)]
    if rest == "":
        if not body:
            return anchor, alias, items, ""
        if any(not l.strip().startswith("- ") and l.strip() != "-" for l in body):
            raise Unsafe(f"line {key_line + 1}: {key} is neither a scalar nor a block sequence")
        items = []
        item_indent = indent_of(body[0])
        for line in body:
            if indent_of(line) != item_indent:
                raise Unsafe(f"{key}: a nested or misaligned list item: {line.strip()}")
            items.append(scalar(line.strip()[2:]))
        return anchor, alias, items, value
    if rest[:1] in ("|", ">"):
        if not re.match(r"^[|>][+-]?[0-9]?$", rest):
            raise Unsafe(f"line {key_line + 1}: an unexpected block scalar header {rest}")
        value = " ".join(l.strip() for l in body)
        return anchor, alias, items, value
    if body:
        raise Unsafe(f"line {key_line + 1}: {key} has a scalar and lines under it")
    if rest == "[]":
        return anchor, alias, [], value
    value = scalar(rest)
    return anchor, alias, items, value


def parse(text):
    lines = text.split("\n")
    entries, sections, index = [], {}, 0
    while index < len(lines):
        line = lines[index]
        if blank_or_comment(line):
            index += 1
            continue
        if indent_of(line) != 0:
            raise Unsafe(f"line {index + 1}: indented text outside a section")
        match = SECTION_RE.match(line)
        if not match or match.group("key") not in SECTIONS:
            raise Unsafe(f"line {index + 1}: not a Trivy ignore section: {line.strip()}")
        key, rest = match.group("key"), re.sub(r"[ \t]*#.*$", "", match.group("rest"))
        if key in sections:
            raise Unsafe(f"line {index + 1}: section {key} twice")
        sections[key] = index
        index += 1
        if rest == "[]":
            continue
        if rest != "":
            raise Unsafe(f"line {index}: section {key} is not a block sequence")
        end = index
        while end < len(lines) and (blank_or_comment(lines[end]) or indent_of(lines[end]) > 0):
            end += 1
        entries.extend(parse_section(lines, key, index, end))
        index = end
    # paths and purls are lists, also through an alias: a scalar would match as text.
    for entry in entries:
        for list_key in ("paths", "purls"):
            if entry.field(list_key) is None:
                continue
            value = resolve(entries, list_key, entry)
            if not isinstance(value, list):
                raise Unsafe(f"{entry.field('id').value}: {list_key} is not a list")
            if list_key == "purls":
                for purl in value:
                    split_purl(purl, pattern=True)
    return lines, entries, sections


def parse_section(lines, section, start, end):
    item_lines = [i for i in range(start, end) if not blank_or_comment(lines[i])
                  and lines[i].lstrip(" ").startswith("- ")]
    if not item_lines:
        if any(not blank_or_comment(lines[i]) for i in range(start, end)):
            raise Unsafe(f"line {start}: section {section} holds text that is not a list of entries")
        return []
    item_indent = indent_of(lines[item_lines[0]])
    items = [i for i in item_lines if indent_of(lines[i]) == item_indent]
    first_text = next(i for i in range(start, end) if not blank_or_comment(lines[i]))
    if first_text != items[0]:
        raise Unsafe(f"line {first_text + 1}: text before the first entry of {section}")
    entries = []
    for position, item in enumerate(items):
        block_end = items[position + 1] if position + 1 < len(items) else end
        # Comments right above the next entry belong to it.
        while block_end - 1 > item and blank_or_comment(lines[block_end - 1]):
            block_end -= 1
        block_start = item
        while block_start - 1 >= start and blank_or_comment(lines[block_start - 1]) and \
                (position == 0 or block_start - 1 >= entries[-1].end):
            block_start -= 1
        if position == 0:
            block_start = item if lines[item - 1:item] and not blank_or_comment(lines[item - 1]) else block_start
        entries.append(parse_entry(lines, section, block_start, item, block_end, item_indent))
    return entries


def parse_entry(lines, section, start, item, end, item_indent):
    field_indent = item_indent + 2
    keys = []  # (key, line, value text)
    first = lines[item][item_indent + 2 :]
    if first.strip():
        keys.append((item, first))
    for index in range(item + 1, end):
        line = lines[index]
        if blank_or_comment(line):
            continue
        if indent_of(line) < field_indent:
            raise Unsafe(f"line {index + 1}: misaligned text in an entry")
        if indent_of(line) == field_indent:
            keys.append((index, line[field_indent:]))
    fields = {}
    for position, (line_index, text) in enumerate(keys):
        match = KEY_RE.match(text)
        if not match:
            raise Unsafe(f"line {line_index + 1}: not a key: {text.strip()}")
        key = match.group("key")
        if key in fields:
            raise Unsafe(f"line {line_index + 1}: {key} twice in one entry")
        field_end = keys[position + 1][0] if position + 1 < len(keys) else end
        anchor, alias, items, value = parse_value(
            lines, key, line_index, match.group("value"), line_index + 1, field_end, field_indent)
        if key == "expired_at" and alias is None and (items is not None or any(
                not blank_or_comment(l) for l in lines[line_index + 1 : field_end])):
            raise Unsafe(f"line {line_index + 1}: expired_at is not a one-line date")
        fields[key] = Field(key, line_index, field_end, anchor, alias, items, value)
    if "id" not in fields or fields["id"].value in (None, ""):
        raise Unsafe(f"line {item + 1}: an entry without an id")
    return Entry(section, start, item, end, fields)


def resolve(entries, key, entry):
    field = entry.field(key)
    if field is None:
        return None
    if field.alias is None:
        return field.items if field.items is not None else field.value
    for other in entries:
        for candidate in other.fields.values():
            if candidate.anchor == field.alias and candidate.start < field.start:
                return candidate.items if candidate.items is not None else candidate.value
    raise Unsafe(f"line {field.start + 1}: alias *{field.alias} has no anchor before it")


def to_day(text):
    if text is None or not DATE_RE.match(text):
        return None
    try:
        return datetime.date.fromisoformat(text)
    except ValueError:
        return None


def due_entries(entries, today, window):
    due, bad = [], []
    for entry in entries:
        expiry = to_day(resolve(entries, "expired_at", entry))
        if expiry is None:
            bad.append(entry)
        elif (expiry - today).days <= window:
            due.append(entry)
    return due, bad


def findings_of(paths):
    found = []  # (id, vendor ids, target, pkg path, purl)
    for path in paths:
        with open(path, encoding="utf-8") as handle:
            report = json.load(handle)
        if not isinstance(report, dict) or "SchemaVersion" not in report:
            raise Unsafe(f"{path} is not a Trivy JSON report")
        for result in report.get("Results") or []:
            for vuln in result.get("Vulnerabilities") or []:
                found.append((
                    vuln.get("VulnerabilityID", ""),
                    set(vuln.get("VendorIDs") or []),
                    result.get("Target", ""),
                    vuln.get("PkgPath", ""),
                    (vuln.get("PkgIdentifier") or {}).get("PURL", ""),
                    f"{vuln.get('VulnerabilityID', '')} {vuln.get('PkgName', '')}"
                    f"@{vuln.get('InstalledVersion', '')} {vuln.get('PkgPath') or result.get('Target', '')}",
                ))
    return found


def split_purl(purl, pattern=False, loose=False):
    """pkg:type/namespace/name@version?qualifiers#subpath as ((type, namespace, name), version,
    qualifiers, subpath), percent escapes decoded, or None when it is not a package URL. The
    version is split from the last segment only, so a scoped name such as @babel/core stays a
    namespace and a name."""
    if not purl.startswith("pkg:"):
        return None
    rest, _, subpath = purl[4:].lstrip("/").partition("#")
    rest, _, query = rest.partition("?")
    segments = [segment for segment in rest.split("/") if segment]
    if len(segments) < 2:
        return None
    kind, last = segments[0].lower(), segments[-1]
    name, _, version = last.rpartition("@") if "@" in last[1:] else (last, "", "")
    namespace = "/".join(urllib.parse.unquote(segment) for segment in segments[1:-1])
    qualifiers = {}
    for pair in query.split("&"):
        if pair:
            key, _, value = pair.partition("=")
            if pattern and key.lower() in qualifiers:
                raise Unsafe(f"the qualifier {key.lower()!r} twice in {purl}")
            qualifiers[key.lower()] = urllib.parse.unquote(value)
    name = urllib.parse.unquote(name)
    # Loosely, names compare without case (and, for pypi, with _ and - alike), as packageurl-go
    # normalizes some types: that only decides which entries to keep, so it never drops one Trivy
    # still applies. The account of uncovered findings compares exactly, so it never hides one.
    if loose:
        namespace, name = namespace.lower(), name.lower()
        if kind == "pypi":
            name = name.replace("_", "-")
    return ((kind, namespace, name), urllib.parse.unquote(version), qualifiers,
            "/".join(urllib.parse.unquote(s) for s in subpath.split("/") if s))


def purl_matches(pattern, purl, loose=False):
    """Trivy's rule: the package must be the same, and the version and each qualifier the
    pattern sets must match; a pattern without a version matches every version."""
    want, have = split_purl(pattern, pattern=True, loose=loose), split_purl(purl, loose=loose)
    if want is None or have is None:
        return pattern == purl
    if want[0] != have[0] or want[3] != have[3]:
        return False
    if want[1] and want[1] != have[1]:
        return False
    return all(have[2].get(key) == value for key, value in want[2].items())


def id_matches(entry_id, finding):
    return entry_id == finding[0] or entry_id in finding[1]


def path_matches(pattern, finding):
    places = [place for place in (finding[2], finding[3]) if place]
    if not is_glob(pattern):
        return pattern in places
    return any(glob_match(pattern, place) for place in places)


def covered(entries, finding):
    for entry in entries:
        if entry.section != "vulnerabilities" or not id_matches(entry.field("id").value, finding):
            continue
        paths = resolve(entries, "paths", entry)
        purls = resolve(entries, "purls", entry)
        # Trivy requires every filter an entry sets to match; one it does not set matches all.
        path_ok = not paths or any(path_matches(p, finding) for p in paths)
        purl_ok = not purls or any(purl_matches(p, finding[4]) for p in purls)
        if path_ok and purl_ok:
            return True
    return False


def apply(text, today, window, extend, reports):
    lines, entries, sections = parse(text)
    due, bad = due_entries(entries, today, window)
    if bad:
        raise ValueError("an entry without a valid expired_at: " +
                         ", ".join(e.field("id").value for e in bad))
    not_vuln = [e for e in due if e.section != "vulnerabilities"]
    if not_vuln:
        raise ValueError("due entries outside vulnerabilities, which no image scan can verify: " +
                         ", ".join(f"{e.section} {e.field('id').value}" for e in not_vuln))
    found = findings_of(reports)
    new_date = (today + datetime.timedelta(days=extend)).isoformat()
    replace = {}  # line index -> replacement lines (None: delete)
    dropped, narrowed, extended, kept_whole = [], [], [], []
    extended_dates, extended_entries = [], []
    drop_entries = []
    for entry in entries:
        if entry.section != "vulnerabilities":
            continue
        entry_id = entry.field("id").value
        # A finding the entry's purls leave out is not the entry's: Trivy would not ignore it.
        entry_purls = resolve(entries, "purls", entry)
        hits = [f for f in found if id_matches(entry_id, f) and
                (not entry_purls or any(purl_matches(p, f[4], loose=True) for p in entry_purls))]
        if not hits:
            drop_entries.append(entry)
            dropped.append(entry_id)
            continue
        paths_field = entry.field("paths")
        if paths_field is not None:
            paths = resolve(entries, "paths", entry) or []
            matched = [p for p in paths if any(path_matches(p, f) for f in hits)]
            if not matched:
                kept_whole.append(entry_id)
            elif len(matched) < len(paths):
                if paths_field.alias or (paths_field.anchor and any(
                        f.alias == paths_field.anchor for e in entries for f in e.fields.values())):
                    kept_whole.append(f"{entry_id} (its paths are shared through an anchor)")
                else:
                    # A glob is never trimmed: what it matches is Trivy's to decide.
                    gone = [p for p in paths if p not in matched and not is_glob(p)]
                    for index in range(paths_field.start + 1, paths_field.end):
                        line = lines[index]
                        if not blank_or_comment(line) and scalar(line.strip()[2:]) in gone:
                            replace[index] = None
                    if gone:
                        narrowed.append((entry_id, gone))
        if entry in due:
            expiry_field = entry.field("expired_at")
            if expiry_field.alias:
                raise Unsafe(f"line {expiry_field.start + 1}: expired_at through an alias")
            if expiry_field.anchor and any(f.alias == expiry_field.anchor
                                           for e in entries for f in e.fields.values()):
                raise Unsafe(f"line {expiry_field.start + 1}: the expiry is shared through "
                             f"&{expiry_field.anchor}, so extending it would change its other uses")
            old = lines[expiry_field.start]
            # The value, after the key and an anchor: never a date inside the anchor's name.
            new, count = re.subn(
                r"^(\s*(?:-\s+)?expired_at:[ \t]+(?:&[^\s]+[ \t]+)?)(['\"]?)\d{4}-\d{2}-\d{2}\2",
                lambda match: f"{match.group(1)}{match.group(2)}{new_date}{match.group(2)}", old, count=1)
            if count != 1:
                raise Unsafe(f"line {expiry_field.start + 1}: cannot find the expiry date to replace")
            replace[expiry_field.start] = [new]
            extended_dates.append((expiry_field.start, new_date))
            extended.append(entry_id)
            extended_entries.append(entry)
    # A dropped entry's anchors move to the first entry left that uses them.
    for entry in drop_entries:
        for field in entry.fields.values():
            if not field.anchor:
                continue
            users = [(e, f) for e in entries if e not in drop_entries for f in e.fields.values()
                     if f.alias == field.anchor]
            if not users:
                continue
            target_entry, target = min(users, key=lambda pair: pair[1].start)
            if target.start == target_entry.item_line:
                raise Unsafe(f"line {target.start + 1}: an alias on the entry's first line")
            if field.start == entry.item_line:
                raise Unsafe(f"line {field.start + 1}: an anchor on the entry's first line")
            moved = lines[field.start:field.end]
            while moved and blank_or_comment(moved[-1]):
                moved.pop()
            shift = indent_of(lines[target.start]) - indent_of(lines[field.start])
            if shift:
                moved = [(" " * shift + l) if shift > 0 else l[-shift:] for l in moved]
            # The value moves under the alias's own key.
            first = moved[0]
            moved[0] = first[: indent_of(first)] + target.key + first[indent_of(first) + len(field.key) :]
            replace[target.start] = moved
        for index in range(entry.start, entry.end):
            replace[index] = None
    out = []
    for index, line in enumerate(lines):
        if index in replace:
            if replace[index] is not None:
                out.extend(replace[index])
        else:
            out.append(line)
    result = "\n".join(out)
    # A section left with no entries becomes an empty list.
    left = [e for e in entries if e.section == "vulnerabilities" and e not in drop_entries]
    if "vulnerabilities" in sections and not left and \
            any(e.section == "vulnerabilities" for e in entries):
        result = re.sub(r"(?m)^vulnerabilities:[ \t]*$", "vulnerabilities: []", result, count=1)
    result = re.sub(r"\n{3,}", "\n\n", result)
    # The result must read back, with every survivor and nothing else.
    _, after, _ = parse(result)
    if sorted(e.field("id").value for e in after if e.section == "vulnerabilities") != \
            sorted(e.field("id").value for e in left):
        raise Unsafe("the rewritten file does not read back to the entries kept")
    for entry in after:
        for key in ("paths", "purls", "expired_at", "statement"):
            resolve(after, key, entry)
    after_vulns = [e for e in after if e.section == "vulnerabilities"]
    for before, now in zip(left, after_vulns):
        if before in extended_entries and resolve(after, "expired_at", now) != new_date:
            raise Unsafe(f"{now.field('id').value}'s expiry did not become {new_date}")
    _, after_bad = due_entries(after, today, window)
    if after_bad:
        raise Unsafe("the rewritten file has an entry without a valid expired_at")
    uncovered = sorted({f[5] for f in found if not covered(after, f)})
    return result, {
        "due": [e.field("id").value for e in due], "dropped": dropped, "narrowed": narrowed,
        "extended": extended, "kept_whole": kept_whole, "uncovered": uncovered,
        "new_date": new_date,
    }


def summary(account, reports_count):
    out = [f"Entries due (expiring within the window, or expired): {', '.join(account['due'])}.", ""]
    out.append(f"Re-scanned {reports_count} image report(s) with the latest Trivy, without the "
               "ignore file.")
    out.append("")
    if account["dropped"]:
        out.append("**Dropped**, no longer found in any scanned image:")
        out += [f"- `{i}`" for i in account["dropped"]]
        out.append("")
    if account["narrowed"]:
        out.append("**Paths trimmed**, the finding is gone from them:")
        out += [f"- `{i}`: " + ", ".join(f"`{p}`" for p in gone) for i, gone in account["narrowed"]]
        out.append("")
    if account["extended"]:
        out.append(f"**Extended to {account['new_date']}**, still found:")
        out += [f"- `{i}`" for i in account["extended"]]
        out.append("")
    if account["kept_whole"]:
        out.append("**Kept unchanged** (found, but the paths could not be matched safely):")
        out += [f"- `{i}`" for i in account["kept_whole"]]
        out.append("")
    if account["uncovered"]:
        out.append("**Not covered by any entry**: the gate fails on these whatever this PR does; "
                   "fix them, or add a reviewed entry by hand:")
        out.append("")
        out.append("```text")
        out += account["uncovered"]
        out.append("```")
        out.append("")
    out.append("Before merging, check that each extended entry's statement is still true (the "
               "versions it names, why it cannot be fixed yet).")
    return "\n".join(out) + "\n"


BODY_START = "<!-- trivyignore-refresh:start -->"
BODY_END = "<!-- trivyignore-refresh:end -->"


def merge_body(current, section):
    """The pull request description with its generated section replaced by section, and every
    line outside it kept; a description without the section gets it appended."""
    generated = f"{BODY_START}\n{section.rstrip()}\n{BODY_END}"
    lines = current.split("\n")
    # Only markers on lines of their own count: quoted inline, they are a reviewer's text.
    starts = [i for i, line in enumerate(lines) if line.strip() == BODY_START]
    ends = [i for i, line in enumerate(lines) if line.strip() == BODY_END]
    if not starts and not ends:
        return (current.rstrip() + "\n\n" + generated) if current.strip() else generated
    if len(starts) != 1 or len(ends) != 1 or ends[0] < starts[0]:
        raise ValueError("the pull request description has its trivyignore-refresh markers "
                         "more than once or out of order")
    return "\n".join(lines[: starts[0]] + generated.split("\n") + lines[ends[0] + 1 :])


def main(argv):
    try:
        if len(argv) == 4 and argv[0] == "check":
            _, entries, _ = parse(open(argv[1], encoding="utf-8").read())
            today = to_day(argv[2])
            if today is None:
                raise ValueError(f"TODAY '{argv[2]}' is not a YYYY-MM-DD date")
            due, bad = due_entries(entries, today, int(argv[3]))
            for entry in bad:
                print(f"::error file={argv[1]}::{entry.field('id').value}: expired_at "
                      f"'{resolve(entries, 'expired_at', entry) or ''}' is not a YYYY-MM-DD date.",
                      file=sys.stderr)
            for entry in due:
                print(f"{entry.field('id').value} expires on {resolve(entries, 'expired_at', entry)}.",
                      file=sys.stderr)
            if bad:
                return 1
            print(f"due={len(due)}")
            return 0
        if len(argv) >= 7 and argv[0] == "apply":
            today = to_day(argv[2])
            if today is None:
                raise ValueError(f"TODAY '{argv[2]}' is not a YYYY-MM-DD date")
            text = open(argv[1], encoding="utf-8").read()
            result, account = apply(text, today, int(argv[3]), int(argv[4]), argv[7:])
            with open(argv[5], "w", encoding="utf-8") as handle:
                handle.write(result)
            with open(argv[6], "w", encoding="utf-8") as handle:
                handle.write(summary(account, len(argv[7:])))
            return 0
        if len(argv) == 4 and argv[0] == "body":
            current = sys.stdin.read() if argv[1] == "-" else open(argv[1], encoding="utf-8").read()
            section = open(argv[2], encoding="utf-8").read()
            merged = merge_body(current, section)
            with open(argv[3], "w", encoding="utf-8") as handle:
                handle.write(merged)
            print("unchanged" if merged == current else "changed")
            return 0
        print("usage: refresh.py check FILE TODAY WINDOW | "
              "apply FILE TODAY WINDOW EXTEND OUT SUMMARY REPORT... | body CURRENT SECTION OUT",
              file=sys.stderr)
        return 2
    except Unsafe as error:
        print(f"::error::{argv[1]}: {error}. Nothing was changed.", file=sys.stderr)
        return 2
    except RecursionError:
        print(f"::error::{argv[1]}: nested too deeply to read safely. Nothing was changed.", file=sys.stderr)
        return 2
    except (ValueError, OSError, json.JSONDecodeError) as error:
        print(f"::error::{error}. Nothing was changed.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
