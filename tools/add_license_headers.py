#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""
add_license_headers.py — Insert a per-file SPDX license header into every
git-tracked source file, keyed to the license boundary between the core
(Apache 2.0) and enterprise (commercially licensed) trees.

Why this exists
---------------
The repository is dual-licensed (Apache 2.0 for the core, a commercial license for
enterprise/ — see LICENSE-BOUNDARY.md).  This tool stamps the matching license at the top of
every git-tracked source file, so the boundary is visible per file and
machine-checkable via the SPDX tag rather than inferred from the path.

Tier selection (mirrors LICENSE-BOUNDARY.md)
--------------------------------------------
  enterprise/**  -> the license in LICENSE.enterprise, by its SPDX tag
  everything else -> Apache 2.0 (SPDX-License-Identifier: Apache-2.0)

Design rules
------------
  * The file list comes from `git ls-files` (C, Rust, SQL, Python, shell
    and Perl files), so vendored dependencies (.venv/, venv/,
    node_modules/) and anything .gitignore'd are never touched.  The
    generated extension scripts and paper/ are skipped.
  * Idempotent: a file that already has the current header is left alone;
    safe to re-run after adding new files.  If a header is present but its
    copyright line is stale (e.g. an old hardcoded year), only that one
    line is rewritten — the body is not disturbed.
  * Shebang-safe: the header is inserted *after* a leading `#!` line.
  * The header goes at the very top (after any shebang), ABOVE any
    existing file-purpose comment — the two are complementary.

Usage
-----
  python3 tools/add_license_headers.py            # apply in place
  python3 tools/add_license_headers.py --check    # exit 1 if a header is missing or its copyright line is stale (for CI)
  python3 tools/add_license_headers.py --dry-run   # list what would change, touch nothing
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
# No year in the per-file copyright line: copyright subsists from creation
# regardless of the notice year, and a hardcoded per-file year goes stale the
# moment a file is edited in a later year.  The canonical copyright year/range
# lives once in the root NOTICE file (matching TimescaleDB's year-free per-file
# header convention).
# The per-file line names the project's authors; who holds the copyright
# is stated once, in NOTICE and the root license files, so a change of
# holder touches those files and not every source file.
HOLDER = "The PlexariDB Authors"

# ext -> (line_prefix, block_open, block_close)
#   block_open/close are None for line-comment languages.
COMMENT = {
    ".c":  (" * ", "/*", " */"),
    ".h":  (" * ", "/*", " */"),
    ".rs": ("// ", None, None),
    ".sql": ("-- ", None, None),
    ".py": ("# ", None, None),
    ".sh": ("# ", None, None),
    ".pl": ("# ", None, None),
}

# Path-prefix -> (license prose, SPDX id, root license file)
TIERS = [
    ("enterprise/", ("the Business Source License 1.1", "BUSL-1.1", "LICENSE.enterprise")),
    ("",            ("the Apache License 2.0",           "Apache-2.0", "LICENSE")),
]


def is_generated(relpath: str) -> bool:
    """Build artifacts assembled by tools/build_*_sql.sh.  They are derived
    from already-headered source and carry an auto-generated preamble that
    names the license in prose; they are not hand-edited source, so they're
    neither headered nor flagged by --check."""
    name = relpath.rsplit("/", 1)[-1]
    return name in {
        "plexaridb--0.1.0.sql",
        "plexaridb_enterprise--0.1.0.sql",
    }


def is_outside_the_product(relpath: str) -> bool:
    """paper/ is research that the public repository leaves out, and its
    third_party files carry their authors' licenses, not ours."""
    return relpath.startswith("paper/")


def tier_for(relpath: str):
    for prefix, spec in TIERS:
        if relpath.startswith(prefix):
            return spec
    raise AssertionError("unreachable: empty-prefix tier is the catch-all")


def header_lines(relpath: str):
    """Return the header as a list of raw text lines (no trailing newlines)."""
    license_prose, spdx, license_file = tier_for(relpath)
    body = [
        f"Copyright (c) {HOLDER}",
        "",
        f"This file is part of PlexariDB and is licensed under",
        f"{license_prose}. See {license_file} and NOTICE in the repository root.",
        "",
        f"SPDX-License-Identifier: {spdx}",
    ]
    return body


def render(ext: str, relpath: str) -> str:
    prefix, b_open, b_close = COMMENT[ext]
    body = header_lines(relpath)
    out = []
    if b_open:
        out.append(b_open)
    for line in body:
        # avoid trailing whitespace on blank comment lines
        out.append((prefix + line).rstrip() if line else prefix.rstrip())
    if b_close:
        out.append(b_close)
    return "\n".join(out) + "\n"


def has_header(text: str) -> bool:
    # Only look near the top: the header, after any shebang, ends within the
    # first 12 lines.
    return "SPDX-License-Identifier:" in "\n".join(text.splitlines()[:12])


# Matches a copyright line in any of our comment styles, with or WITHOUT a
# leading year/range and naming ANY holder, so a header carrying a hardcoded
# year or a holder other than HOLDER is recognized and rewritten to the
# current, year-free form (--check reports it).
COPYRIGHT_RE = re.compile(
    r"^(?P<pre>\s*(?:/\*|\*|//|--|#)\s*)Copyright \(c\) (?:\d{4}(?:[-–]\d{4})?\s+)?"
    r"(?P<holder>\S.*?)\s*$"
)


def fix_stale_copyright(text: str) -> str | None:
    """If an already-headered file's copyright line differs from the current
    expected form (e.g. it still carries a hardcoded year), rewrite just that
    one line.  Returns the new text, or None if nothing needed changing."""
    lines = text.splitlines(keepends=True)
    for i, line in enumerate(lines[:12]):
        m = COPYRIGHT_RE.match(line.rstrip("\n"))
        if not m:
            continue
        nl = "\n" if line.endswith("\n") else ""
        expected = f"{m.group('pre')}Copyright (c) {HOLDER}{nl}"
        if line == expected:
            return None  # already current
        lines[i] = expected
        return "".join(lines)
    return None


def process(path: Path, *, check: bool, dry_run: bool) -> bool:
    """Return True if the file is missing a header (i.e. would be / needs changing)."""
    ext = path.suffix
    if ext not in COMMENT:
        return False
    rel = path.relative_to(REPO).as_posix()
    if is_generated(rel) or is_outside_the_product(rel):
        return False
    text = path.read_text(encoding="utf-8")
    if has_header(text):
        # Header present — make sure its copyright line is current.
        fixed = fix_stale_copyright(text)
        if fixed is None:
            return False
        if check or dry_run:
            return True
        path.write_text(fixed, encoding="utf-8")
        return True

    if check or dry_run:
        return True

    lines = text.split("\n")
    insert_at = 0
    # Keep a shebang on line 1.
    if lines and lines[0].startswith("#!"):
        insert_at = 1
    block = render(ext, rel)
    # Blank line between header and following content, if there is content.
    sep = "\n" if (insert_at < len(lines) and lines[insert_at].strip()) else ""
    new_text = "\n".join(lines[:insert_at])
    if insert_at:
        new_text += "\n"
    new_text += block + sep + "\n".join(lines[insert_at:])
    path.write_text(new_text, encoding="utf-8")
    return True


def main() -> int:
    check = "--check" in sys.argv
    dry_run = "--dry-run" in sys.argv

    tracked = subprocess.run(
        ["git", "-C", str(REPO), "ls-files", "*.c", "*.h", "*.rs", "*.sql", "*.py", "*.sh", "*.pl"],
        capture_output=True, text=True, check=True,
    ).stdout.split()

    missing = []
    for rel in tracked:
        p = REPO / rel
        if not p.is_file():
            continue
        if process(p, check=check, dry_run=dry_run):
            missing.append(rel)

    if check:
        if missing:
            print(f"{len(missing)} file(s) missing a license header or naming another copyright holder:")
            for m in missing:
                print(f"  {m}")
            return 1
        print(f"All {len(tracked)} tracked source files have a license header.")
        return 0

    verb = "would update" if dry_run else "updated"
    print(f"{verb} {len(missing)} file(s); {len(tracked) - len(missing)} already had a header.")
    for m in missing:
        print(f"  {m}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
