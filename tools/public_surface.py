# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""The surface a user of PlexariDB calls, and what a release does to it.

The surface is what a user's code or configuration names: the extension's
SQL functions, its tables, views and types, the server settings
(plexaridb.*), the version of the C interface the two extensions share,
and the enterprise extension's functions, tables, views, types and
settings.  Two files record it as it was at the last release:
sql/generated/released_surface.txt for the extension and
enterprise/released_surface.txt for the enterprise extension (whose names
the Apache tree does not carry).  Something recorded there that the tree no
longer offers is a breaking change, and the CHANGELOG's Unreleased section
must say so in an entry carrying a "**Breaking:**" line that names it.

A function still offered under the same name counts as offered when one of
its definitions accepts every call the released one did: the released input
arguments, with the same types and names, come first, and every argument
after them has a default or is VARIADIC.
sql/generated/function_arguments.txt holds the full argument lists,
defaults included (check-extension-inventory.sh keeps it in step with the
installed build); sql/generated/extension_functions.txt holds the
identities, which are what a release records.  The enterprise extension's
functions are recorded by name.

Names that begin with an underscore are internal and not part of the
surface.  Not covered: what a function returns, Cypher and Bolt behaviour,
the store's file format, and a relation renamed by ALTER (its CREATE text
stays).

Commands (each takes the repository root):
  snapshot ROOT TIER VERSION  print the surface of TIER (core or
                              enterprise) in the tree at ROOT, headed with
                              VERSION, in the released files' format
  check ROOT                  fail when a released item is gone and no
                              breaking entry names it
  next-version ROOT           print the version the Unreleased section
                              calls for, and why
  section ROOT VERSION        print the CHANGELOG section of VERSION
  selftest                    run the compatibility rule's own cases
"""

import fnmatch
import os
import re
import sys

RELEASED = {"core": "sql/generated/released_surface.txt",
            "enterprise": "enterprise/released_surface.txt"}
IDENTITIES = "sql/generated/extension_functions.txt"
ARGUMENTS = "sql/generated/function_arguments.txt"
CHANGELOG = "CHANGELOG.md"
ABI_HEADER = "src/include/plexaridb_abi.h"
ABI_NAME = "PLEXARIDB_ABI_VERSION"
KINDS = {"core": ("abi", "function", "relation", "type", "setting"),
         "enterprise": ("function", "relation", "type", "setting")}
# A pattern names a family only with this much before its first wildcard:
# `pdb_old_name_*` names one; `pdb_*` or `*` would waive every removal.
PATTERN_PREFIX = 8


def read(root, rel):
    with open(os.path.join(root, rel), encoding="utf-8") as f:
        return f.read()


def has_enterprise(root):
    return os.path.isdir(os.path.join(root, "enterprise", "sql"))


def files(root, top, ext, skip=()):
    base = os.path.join(root, top)
    for dirpath, dirnames, names in os.walk(base):
        dirnames[:] = sorted(d for d in dirnames
                             if os.path.relpath(os.path.join(dirpath, d), root) not in skip)
        for n in sorted(names):
            if n.endswith(ext):
                yield os.path.join(dirpath, n)


def strip_sql_comments(text):
    """The text with its comments blanked; a comment marker inside a quoted
    string or identifier is text."""
    out, i, n = [], 0, len(text)
    while i < n:
        c = text[i]
        if c in "'\"":
            j = i + 1
            while j < n:
                if text[j] == c:
                    if j + 1 < n and text[j + 1] == c:
                        j += 2
                        continue
                    break
                j += 1
            out.append(text[i:j + 1])
            i = j + 1
        elif text.startswith("--", i):
            j = text.find("\n", i)
            i = n if j < 0 else j
            out.append(" ")
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            i = n if j < 0 else j + 2
            out.append(" ")
        else:
            out.append(c)
            i += 1
    return "".join(out)


def public(name):
    return not name.split(".")[-1].startswith("_")


def function_name(line):
    return line.split("(", 1)[0]


IDENT = r'(?:"[^"]+"|[A-Za-z_][A-Za-z0-9_$]*)'
REL_RE = re.compile(r"\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:UNLOGGED\s+|FOREIGN\s+)?"
                    r"(?:TABLE|VIEW|MATERIALIZED\s+VIEW)\s+(?:IF\s+NOT\s+EXISTS\s+)?"
                    rf"({IDENT}(?:\.{IDENT})?)", re.I)
TYPE_RE = re.compile(rf"\bCREATE\s+(?:TYPE|DOMAIN)\s+({IDENT}(?:\.{IDENT})?)", re.I)
FN_RE = re.compile(r"\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE)\s+"
                   rf"({IDENT}(?:\.{IDENT})?)\s*\(", re.I)
SET_RE = re.compile(r'DefineCustom[A-Za-z]+Variable\(\s*"(plexaridb[^"]*)"')


def qualified(name):
    """A relation's or type's name as recorded: bare in the extension's own
    schema (or unqualified), schema-qualified elsewhere."""
    parts = [p.strip('"').lower() if not p.startswith('"') else p.strip('"')
             for p in re.findall(IDENT, name)]
    if len(parts) == 2 and parts[0] != "plexaridb":
        return f"{parts[0]}.{parts[1]}"
    return parts[-1]


def sql_names(paths, pattern):
    out = set()
    for path in paths:
        with open(path, encoding="utf-8") as f:
            for m in pattern.finditer(strip_sql_comments(f.read())):
                name = qualified(m.group(1))
                if public(name):
                    out.add(name)
    return out


def settings(root, top):
    out = set()
    for path in files(root, top, ".c"):
        with open(path, encoding="utf-8", errors="replace") as f:
            out.update(SET_RE.findall(f.read()))
    return out


def surface(root, tier):
    """Every item of a tier's surface in the tree at root, by kind."""
    out = {k: set() for k in KINDS[tier]}
    if tier == "core":
        m = re.search(rf"^#define\s+{ABI_NAME}\s+(\d+)", read(root, ABI_HEADER), re.M)
        if m:
            out["abi"].add(m.group(1))
        for line in read(root, IDENTITIES).splitlines():
            if line.strip() and public(function_name(line)):
                out["function"].add(line.strip())
        sql = list(files(root, "sql/extension", ".sql", skip=("sql/extension/versions",)))
        sql += list(files(root, "sql/modules", ".sql"))
        out["relation"] = sql_names(sql, REL_RE)
        out["type"] = sql_names(sql, TYPE_RE)
        out["setting"] = settings(root, "src")
    else:
        sql = list(files(root, "enterprise/sql", ".sql"))
        out["function"] = sql_names(sql, FN_RE)
        out["relation"] = sql_names(sql, REL_RE)
        out["type"] = sql_names(sql, TYPE_RE)
        out["setting"] = settings(root, "enterprise/src")
    return out


def render(tier, version, items):
    lines = ["# The surface of the last release: what a user's code or",
             "# configuration names (tools/public_surface.py).  Written by",
             "# scripts/release.sh; never edited by hand.",
             f"version {version}"]
    for kind in KINDS[tier]:
        for item in sorted(items[kind]):
            lines.append(f"{kind} {item}")
    return "\n".join(lines) + "\n"


def load_released(root, tier):
    version, items = None, {k: set() for k in KINDS[tier]}
    for line in read(root, RELEASED[tier]).splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        kind, _, rest = line.partition(" ")
        if kind == "version":
            version = rest.strip()
        elif kind in items:
            items[kind].add(rest.strip())
        else:
            raise SystemExit(f"{RELEASED[tier]}: unknown line {line!r}")
    return version, items


# --- arguments ---------------------------------------------------------------

def split_args(text):
    """Top-level comma split of an argument list; commas and brackets inside
    quoted strings and identifiers are text."""
    out, depth, cur, quote = [], 0, "", None
    i = 0
    while i < len(text):
        ch = text[i]
        if quote:
            cur += ch
            if ch == quote:
                if i + 1 < len(text) and text[i + 1] == quote:
                    cur += quote
                    i += 1
                else:
                    quote = None
        elif ch in "'\"":
            quote = ch
            cur += ch
        elif ch in "([":
            depth += 1
            cur += ch
        elif ch in ")]":
            depth -= 1
            cur += ch
        elif ch == "," and depth == 0:
            out.append(cur.strip())
            cur = ""
        else:
            cur += ch
        i += 1
    if cur.strip():
        out.append(cur.strip())
    return out


# A type whose name is more than one word; an argument that reads as one of
# these has no name.
MULTIWORD_TYPE = re.compile(
    r"(?:double\s+precision|character\s+varying|bit\s+varying|national\s+character"
    r"|(?:timestamp|time)(?:\(\d+\))?\s+with(?:out)?\s+time\s+zone)"
    r"(?:\(\d+(?:,\s*\d+)?\))?(?:\[\])*$", re.I)


def input_args(arglist):
    """(name, type, optional, mode) for each input argument of an argument
    list as pg_get_function_arguments or pg_get_function_identity_arguments
    prints it; optional is a default or VARIADIC."""
    out = []
    for a in split_args(arglist):
        mode = "IN"
        for m in ("INOUT ", "VARIADIC ", "OUT ", "IN "):
            if a.startswith(m):
                mode, a = m.strip(), a[len(m):]
                break
        if mode == "OUT":
            continue
        optional = mode == "VARIADIC"
        d = re.search(r"\s+DEFAULT\s+|\s*=\s*", a)
        if d:
            optional, a = True, a[:d.start()]
        a = " ".join(a.split())
        m = re.match(r'("[^"]+"|[a-z_][a-z0-9_$]*) (.+)$', a)
        if m and not MULTIWORD_TYPE.match(a):
            name, typ = m.group(1), m.group(2)
        else:
            name, typ = "", a
        out.append((name, typ.lower(), optional, mode))
    return out


def accepts(released_identity, current_arguments):
    """Does a current definition accept every call the released one did?"""
    old = input_args(released_identity.split("(", 1)[1].rsplit(")", 1)[0])
    new = input_args(current_arguments.split("(", 1)[1].rsplit(")", 1)[0])
    if len(new) < len(old):
        return False
    for (on, ot, _, om), (nn, nt, _, nm) in zip(old, new):
        # A call by name breaks when the name changes or goes.
        if ot != nt or om != nm or (on and on != nn):
            return False
    return all(opt for _, _, opt, _ in new[len(old):])


# --- the changelog -----------------------------------------------------------

def changelog_sections(root):
    """[(heading, text)] for each '## ' section of the CHANGELOG; a heading
    inside a fenced code block is text."""
    sections, heading, buf, fenced = [], None, [], False
    for line in read(root, CHANGELOG).splitlines(keepends=True):
        if line.startswith("```"):
            fenced = not fenced
        if not fenced and line.startswith("## "):
            if heading is not None:
                sections.append((heading, "".join(buf)))
            heading, buf = line.strip(), []
        else:
            buf.append(line)
    if heading is not None:
        sections.append((heading, "".join(buf)))
    return sections


def unreleased(root):
    for heading, text in changelog_sections(root):
        if heading == "## [Unreleased]":
            return text
    raise SystemExit(f"{CHANGELOG}: no '## [Unreleased]' section")


VERSION_HEADING = re.compile(r"## \[(\d+\.\d+\.\d+(?:-[0-9A-Za-z.]+)?)\] - \d{4}-\d{2}-\d{2}$")


def released_versions(root):
    out = []
    for heading, _ in changelog_sections(root):
        m = VERSION_HEADING.match(heading)
        if m:
            out.append(m.group(1))
    return out


def entries(section):
    """[(subsection, entry text)]: each top-level bullet with its
    continuation and sub-items; subsection None for one before any
    heading."""
    out, sub, cur, fenced = [], None, None, False
    for line in section.splitlines():
        if line.startswith("```"):
            fenced = not fenced
        if not fenced and line.startswith("### "):
            if cur is not None:
                out.append((sub, cur))
                cur = None
            sub = line[4:].strip()
        elif not fenced and (line.startswith("- ") or line.startswith("* ")):
            if cur is not None:
                out.append((sub, cur))
            cur = line + "\n"
        elif cur is not None:
            cur += line + "\n"
    if cur is not None:
        out.append((sub, cur))
    return out


BREAKING = re.compile(r"^\s*[-*] \*\*Breaking:\*\*", re.M)


def breaking_names(section):
    """The backticked names in the breaking entries of a section; a pattern
    counts only with PATTERN_PREFIX characters before its first wildcard."""
    names = set()
    for _, text in entries(section):
        if BREAKING.search(text):
            for m in re.finditer(r"`([^`]+)`", text):
                name = m.group(1).split("(", 1)[0].strip()
                star = name.find("*")
                if star < 0 or star >= PATTERN_PREFIX:
                    names.add(name)
    return names


def named(item_name, names):
    """Is the item named, by itself or by a pattern?  A setting may be named
    without its "plexaridb." prefix."""
    forms = {item_name}
    if item_name.startswith("plexaridb."):
        forms.add(item_name[len("plexaridb."):])
    return any(n in forms or ("*" in n and any(fnmatch.fnmatchcase(f, n) for f in forms))
               for n in names)


# --- commands ----------------------------------------------------------------

def tiers(root):
    return ("core", "enterprise") if has_enterprise(root) else ("core",)


def gone(root, tier):
    """The released items of a tier the tree no longer offers:
    (version, [(kind, item, name)])."""
    version, old = load_released(root, tier)
    new = surface(root, tier)
    args_by_name = {}
    if tier == "core":
        for line in read(root, ARGUMENTS).splitlines():
            if line.strip():
                args_by_name.setdefault(function_name(line), []).append(line.strip())
    out = []
    for kind in KINDS[tier]:
        for item in sorted(old[kind] - new[kind]):
            if kind == "function" and tier == "core":
                name = function_name(item)
                if any(accepts(item, cur) for cur in args_by_name.get(name, [])):
                    continue
                out.append((kind, item, name.split(".")[-1]))
            elif kind == "abi":
                out.append((kind, f"{item} (now {', '.join(sorted(new['abi'])) or 'none'})",
                            ABI_NAME))
            else:
                out.append((kind, item, item))
    return version, out


def problems(root):
    """What check reports, as a list of lines."""
    fails = []
    versions = released_versions(root)
    section = unreleased(root)
    names = breaking_names(section)
    if any(sub is None for sub, _ in entries(section)):
        fails.append("an entry of the Unreleased section comes before any '### ' heading")
    for tier in tiers(root):
        version, missing = gone(root, tier)
        if not versions or versions[0] != version:
            fails.append(f"{RELEASED[tier]} records {version}, the CHANGELOG's last release "
                         f"is {versions[0] if versions else 'none'}: scripts/release.sh "
                         "writes both")
        for kind, item, name in missing:
            if not named(name, names):
                fails.append(f"{kind} {item} was in {version} and is gone, and no breaking "
                             "entry in the CHANGELOG's Unreleased section names it")
    return fails


def cmd_check(root):
    fails = problems(root)
    if fails:
        for f in fails:
            print(f"check-changelog-breaking: {f}")
        print("check-changelog-breaking: a removed or changed item of the released surface "
              "is a breaking change; say so in the Unreleased entry that made it, with a "
              "'  - **Breaking:** <what a user must change>' line and the item's name in "
              f"backticks (`{ABI_NAME}` for the interface version; a pattern such as "
              "`pdb_old_name_*` names a family)")
        return 1
    count = sum(len(gone(root, t)[1]) for t in tiers(root))
    print(f"check-changelog-breaking: OK ({count} released item(s) gone, each named by a "
          "breaking entry)")
    return 0


def split_version(v):
    m = re.fullmatch(r"(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.]+))?", v)
    if not m:
        raise SystemExit(f"{v!r} is not a version (MAJOR.MINOR.PATCH, optionally -PRERELEASE)")
    return int(m.group(1)), int(m.group(2)), int(m.group(3)), m.group(4)


def next_version(root):
    """(version, reason) the Unreleased section calls for; version None when
    there is nothing to release.  After a pre-release, the release it
    previews: its entries are already counted."""
    versions = released_versions(root)
    if not versions:
        raise SystemExit(f"{CHANGELOG}: no released version")
    major, minor, patch, pre = split_version(versions[0])
    items = entries(unreleased(root))
    if pre:
        return (f"{major}.{minor}.{patch}",
                f"{versions[0]} is a pre-release: the release it previews, or another "
                "pre-release of it")
    if not items:
        return None, "the Unreleased section is empty: nothing to release"
    subs = {s or "(no heading)" for s, _ in items}
    breaking = sum(1 for _, t in items if BREAKING.search(t))
    entry_word = "entry" if breaking == 1 else "entries"
    if breaking:
        if major == 0:
            return (f"0.{minor + 1}.0", f"{breaking} breaking {entry_word}; before 1.0 a "
                    "breaking change raises the minor number")
        return f"{major + 1}.0.0", f"{breaking} breaking {entry_word}"
    feature = sorted(subs - {"Fixed", "Security"})
    if feature:
        return (f"{major}.{minor + 1}.0", "entries under " + ", ".join(feature)
                + ": a new or changed feature raises the minor number")
    return f"{major}.{minor}.{patch + 1}", "only fixes: the patch number"


def cmd_next_version(root):
    v, why = next_version(root)
    print(v or "none")
    print(why)
    return 0


def cmd_section(root, version):
    for heading, text in changelog_sections(root):
        if heading.startswith(f"## [{version}]"):
            sys.stdout.write(text.strip("\n") + "\n")
            return 0
    print(f"{CHANGELOG}: no section for {version}", file=sys.stderr)
    return 1


# Cases the compatibility rule must answer; `selftest` runs them.
ACCEPTS_CASES = [
    ("f(a integer)", "f(a integer, b text DEFAULT ','::text)", True),
    ("f(p text)", "f(p text, q text DEFAULT '('::text, r integer DEFAULT 1)", True),
    ("f(a integer)", "f(a integer, b text)", False),
    ("f(a integer)", "f(a integer, VARIADIC b integer[])", True),
    ("f(a integer)", "f(integer)", False),
    ("f(a integer)", "f(b integer)", False),
    ("f(a integer)", "f(a bigint)", False),
    ("f(a integer, b text)", "f(a integer)", False),
    ("f(double precision)", "f(double precision, y integer DEFAULT 1)", True),
    ("f(x double precision)", "f(x double precision)", True),
    ("f(time timestamp with time zone)", "f(t timestamp with time zone)", False),
    ("f(\"Odd Name\" text)", "f(\"Odd Name\" text, b text DEFAULT 'a,b'::text)", True),
    ("f(a integer, OUT b text)", "f(a integer, OUT b text, OUT c text)", True),
]


def cmd_selftest():
    bad = [(o, n, want) for o, n, want in ACCEPTS_CASES if accepts(o, n) != want]
    for o, n, want in bad:
        print(f"public_surface selftest: accepts({o!r}, {n!r}) is not {want}")
    pattern = breaking_names("### Removed\n\n- **x** `pdb_*` and `pdb_old_name_*`.\n"
                             "  - **Breaking:** gone.\n")
    if "pdb_*" in pattern or "pdb_old_name_*" not in pattern:
        bad.append(None)
        print(f"public_surface selftest: a short pattern names a family ({sorted(pattern)})")
    return 1 if bad else 0


def main(argv):
    if len(argv) == 2 and argv[1] == "selftest":
        return cmd_selftest()
    if len(argv) < 3:
        raise SystemExit(__doc__)
    cmd, root = argv[1], argv[2]
    if cmd == "snapshot" and len(argv) == 5 and argv[3] in RELEASED:
        sys.stdout.write(render(argv[3], argv[4], surface(root, argv[3])))
        return 0
    if cmd == "check":
        return cmd_check(root)
    if cmd == "next-version":
        return cmd_next_version(root)
    if cmd == "section" and len(argv) == 4:
        return cmd_section(root, argv[3])
    raise SystemExit(__doc__)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
