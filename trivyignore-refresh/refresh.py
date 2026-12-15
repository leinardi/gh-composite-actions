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
#
# The file is edited as text, so its comments, anchors and layout survive; only the YAML subset
# Trivy ignore files use is read (sections of block-sequence entries with plain or quoted scalars,
# block-sequence lists, block scalars, anchors and aliases), and anything else is refused (exit 2)
# rather than guessed at. Matching keeps on the safe side: a literal path matches a finding's
# target or package path exactly and a glob matches as Trivy's doublestar patterns do, an id also
# matches through a finding's vendor ids, a glob is never trimmed, and an entry whose id is found
# but at none of its paths is kept whole.

import datetime
import json
import re
import sys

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
        return re.sub(r"[ \t]+#.*$", "", text)
    if rest and not rest.startswith("#"):
        raise Unsafe(f"text after a quoted scalar: {text}")
    return value


def is_glob(pattern):
    return any(char in pattern for char in "*?[{\\")


def glob_regex(pattern):
    """Trivy's path patterns (doublestar): ** is any number of whole segments, * and ? stay
    inside one segment, [...] is a class and {a,b} an alternative."""
    out, index, depth = [], 0, 0
    while index < len(pattern):
        char = pattern[index]
        at_segment_start = index == 0 or pattern[index - 1] == "/"
        if pattern.startswith("**", index) and at_segment_start and \
                (index + 2 == len(pattern) or pattern[index + 2] == "/"):
            if index + 2 == len(pattern):
                out.append(".*")
                index += 2
            else:
                out.append("(?:.*/)?")
                index += 3
            continue
        if char == "*":
            out.append("[^/]*")
        elif char == "?":
            out.append("[^/]")
        elif char == "[":
            end = pattern.find("]", index + 2)
            if end < 0:
                raise Unsafe(f"an unterminated class in path {pattern}")
            body = pattern[index + 1 : end]
            if body[:1] in ("!", "^"):
                body = "^" + body[1:]
            out.append("[" + body.replace("\\", "\\\\") + "]")
            index = end
        elif char == "{":
            out.append("(?:")
            depth += 1
        elif char == "}" and depth:
            out.append(")")
            depth -= 1
        elif char == "," and depth:
            out.append("|")
        elif char == "\\" and index + 1 < len(pattern):
            index += 1
            out.append(re.escape(pattern[index]))
        else:
            out.append(re.escape(char))
        index += 1
    if depth:
        raise Unsafe(f"an unterminated alternative in path {pattern}")
    return re.compile("".join(out))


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


def id_matches(entry_id, finding):
    return entry_id == finding[0] or entry_id in finding[1]


def path_matches(pattern, finding):
    places = [place for place in (finding[2], finding[3]) if place]
    if not is_glob(pattern):
        return pattern in places
    regex = glob_regex(pattern)
    return any(regex.fullmatch(place) for place in places)


def covered(entries, finding):
    for entry in entries:
        if entry.section != "vulnerabilities" or not id_matches(entry.field("id").value, finding):
            continue
        paths = resolve(entries, "paths", entry)
        purls = resolve(entries, "purls", entry)
        # Trivy requires every filter an entry sets to match; one it does not set matches all.
        path_ok = not paths or any(path_matches(p, finding) for p in paths)
        purl_ok = not purls or finding[4] in purls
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
    drop_entries = []
    for entry in entries:
        if entry.section != "vulnerabilities":
            continue
        entry_id = entry.field("id").value
        hits = [f for f in found if id_matches(entry_id, f)]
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
            old = lines[expiry_field.start]
            replace[expiry_field.start] = [re.sub(r"\d{4}-\d{2}-\d{2}", new_date, old, count=1)]
            extended.append(entry_id)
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
        print("usage: refresh.py check FILE TODAY WINDOW | "
              "apply FILE TODAY WINDOW EXTEND OUT SUMMARY REPORT...", file=sys.stderr)
        return 2
    except Unsafe as error:
        print(f"::error::{argv[1]}: {error}. Nothing was changed.", file=sys.stderr)
        return 2
    except (ValueError, OSError, json.JSONDecodeError) as error:
        print(f"::error::{error}. Nothing was changed.", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
