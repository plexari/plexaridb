#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
"""Comments explain the code as it stands.

Scans the comments of every tracked source file and prints each line that
does one of four things a reader of the public tree cannot use:

  citation  names an internal tracking id (WO-12, ADR-023, REQ-DOC-SCOPE,
            AC-SCOPE-001.2, INS-005) or a review round (R3.2).  The specs those ids point into do not
            ship with every copy of the code, so the comment must state the
            reason itself: the invariant, the constraint, the failure.
  history   narrates a past state of the code ("used to", "the previous
            version", "split from cypher_exec.c", "in Phase 3 of the
            migration").  The history is in git; the comment says what holds.
  perf      asserts a measured speed ("3x faster", "measured 40 ms").  A
            number goes stale on the next machine; it belongs in the commit
            message and the benchmark record.
  label     names something only the project can resolve, in the source
            under src/, bolt/src/, sql/extension/, sql/modules/,
            enterprise/src/ and enterprise/sql/: a store
            format version ("Store v29", "a v25 base"), a test fixture
            ("the W219 hub"), a benchmark query or scale ("IC12", "SF100"),
            or the hole a deleted id left ("Plan Cache ( - throughput)").
            The comment says what the code handles instead.  The Cypher
            linter's warning codes (W001: ...) are product data and pass.

In C and SQL a small lexer finds every comment, including one that follows
code on its line, and never mistakes a marker inside a string literal for
one.  In Python the tokenizer finds comments and docstrings.  In shell and
YAML a comment is a line that # opens: text after code is not read there,
where a # inside a string cannot be told apart without a parser.
A line, or the comment block that follows a line, holding `keep-id: <why>`
is exempt: an id-shaped string that is data, such as a fixture value.

Markdown is prose, not comments: every line of each Markdown file the
public copy ships is read for citations (a changelog narrates history
and a benchmark page measures speed by design), and for private links: a
link whose target resolves into .internal/ or a path the public copy
drops, or a file under .internal/ quoted in backticks, outside fenced
code.  The reader of the public copy cannot follow either.  What ships is the tracked
tree less the paths scripts/ci/build-public-mirror.sh keeps private, which
it lists; a tracked path of the specs tree or one named by work order
(_wo<n>) that the list does not cover is reported too, as [unpublished],
since the public copy would carry it.  And a work-order number (WO-12) is
reported on any line of any file the public copy ships -- a script's
message, a help string -- but the benchmark records under
bench/comparisons/, which are kept as they were taken.  Specs and generated
files are not scanned, nor documentation that is not Markdown.

usage: check_comment_hygiene.py [--count] [path ...]
  Prints `path:line: [class] text` per finding; --count prints the total.
"""
import ast
import functools
import io
import os
import re
import subprocess
import sys
import tokenize
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

SKIP_PREFIXES = (
    "specs/", "docs/", "sql/extension/versions/",
    "scripts/check_comment_hygiene.py",     # its docstring names the forms
)

HASH_EXTS = {".sh", ".bash", ".yml", ".yaml", ".yml_backup", ".toml", ".cfg", ".conf",
             ".pl", ".pm", ".spec", ".schedule"}
SQL_EXTS = {".sql"}
C_EXTS = {".c", ".h"}

CITATION = re.compile(
    r"\b(?:WO|ADR|INS|MS)-\d+\b"
    r"|\b(?:REQ|AC)-[A-Z][A-Z0-9]*(?:-[A-Z0-9]+)*(?:-\d+(?:\.\d+)?)?\b"
    r"|\bR\d+\.\d+\b|\bround-\d+\b"          # a review round: R3.2
)

HISTORY = re.compile(
    r"\b(it|this|that|we|they|the \w+|which)\s+used to\b"
    r"|\bpreviously\s+(asserted|checked|parsed|ran|returned|did|was|were)\b"
    r"|\bthe (original|first|old|previous)\s+"
    r"(sweep|version|fix|implementation|test|pin|behaviou?r|approach)\b"
    r"|\brefactored\b"
    r"|\bper review feedback\b"
    r"|\bas requested\b"
    r"|\bbefore\s+[A-Z]{2,8}-\d+\b"
    r"|\bthis (pin|test|check) (used to|previously)\b"
    # Where a file came from: a former file or a migration's phase.
    r"|\b(extracted|split|moved) from \S+\.(sql|c|h|py|rs|sh)\b"
    r"|\bin phase \d+ of\b|\bphase \d+ (audit|discovered|moved)\b"
    r"|\bsource ranges? in\b|\breclassification note\b",
    re.I,
)

PERF = re.compile(
    r"\b\d+(\.\d+)?\s*(x|%)\s+(faster|slower)\b"
    r"|\b(is|are|was|were|now|runs?|makes? it)\s+(\w+\s+){0,2}(faster|slower)\b"
    r"|\bmeasured\s+\d+(\.\d+)?\s*(x|%|ms|s)\b",
    re.I,
)

LABEL = re.compile(
    r"\(\s+[-\u2013\u2014]\s"                 # the hole a deleted id left
    r"|\b[Ss]tore v\d+\b|\bv\d+ (?:store|base|format)\b"
    r"|\bW\d{3}\b(?!\s*[:\u2013\u2014])"        # a fixture; not a lint code
    r"|\b(?:SF|IC|ic)\d+\b"                  # LDBC scale factors and queries
)
# Tests and the benchmark harness are left out: a label such as W330 or a
# query name such as IC6 there is usually data the file defines or runs.
LABEL_ROOTS = ("src/", "bolt/src/", "sql/extension/", "sql/modules/",
               "sql/generated/", "enterprise/src/", "enterprise/sql/",
               "tools/", "scripts/", "drivers/", "fuzz/", "docker/",
               "deploy/", ".github/", "tck/")

# Text a user reads is held to the same four classes: the body of every
# COMMENT ON in the SQL under sql/extension/ and sql/modules/ (what \df+ and
# the reference pages show), and the format strings of the server's
# messages in src/ (elog, and errmsg, errdetail, errhint and their kin
# inside ereport, and the Cypher parser's, analyzer's and planner's error
# calls).  There a bare version tag ("v19", "the v23 layout",
# "pre-v29") and a design-document label ("E3 design") are labels too: a
# message names what holds, not the store version or the note that
# introduced it.  A tag inside a path or a dotted version ("/v5", "v4.x")
# is not one.
MESSAGE_LABEL = re.compile(
    r"(?<![\w/.])v\d+\b(?!\.\w)"
    r"|\b[A-Z]\d+ design\b"
)
COMMENT_ON_ROOTS = ("sql/extension/", "sql/modules/")
MESSAGE_ROOTS = ("src/", "enterprise/src/")
COMMENT_ON = re.compile(r"\bCOMMENT\s+ON\s+[^;']*?\bIS\s*", re.I)
MESSAGE_CALL = re.compile(
    r"\b(?:elog|errmsg|errmsg_internal|errmsg_plural|errdetail|errdetail_internal"
    r"|errdetail_log|errdetail_plural|errhint|errhint_plural|errcontext"
    r"|pdb_log_agg_sql|parser_error|planner_error|analyzer_error"
    r"|DefineCustom(?:Bool|Int|Real|String|Enum)Variable)\s*\("
)
RUST_EXTS = {".rs"}

KEEP = re.compile(r"keep-id:\s*\S")

MARKDOWN_EXTS = {".md", ".mdx"}

WORK_ORDER = re.compile(r"\bWO-\d+\b")
RECORDS = "bench/comparisons/"

# Paths that must never ship: the specs tree and anything named by work order.
PRIVATE = re.compile(r"^(specs/|plexari\.toml$|docs/SPECS-AND-CONTRIBUTION\.md$)"
                     r"|(^|/)[^/]*_wo\d+")


@functools.lru_cache(maxsize=None)
def mirror_excludes():
    out = subprocess.run(["bash", "scripts/ci/build-public-mirror.sh", "--list-excludes"],
                         cwd=ROOT, capture_output=True, text=True, check=True).stdout
    return tuple(p for p in out.split("\n") if p)


# Sources the public copy leaves out but that still ship, to the
# enterprise extension's licensees: their comments are held to the same
# rule.
ALWAYS_READ = ("enterprise/sql/", "enterprise/src/")


def excluded(rel, excludes):
    if rel.startswith(ALWAYS_READ):
        return False
    return any(rel == p or rel.startswith(p + "/") for p in excludes)


def marker_comments(lines, line_marker):
    """(line number, text) for each line a marker opens (shell, YAML)."""
    for n, raw in enumerate(lines, 1):
        s = raw.strip()
        if s.startswith(line_marker):
            yield n, s


@functools.lru_cache(maxsize=None)
def _openers(line_marker, quotes):
    """Where the lexers' next token can start: a comment or a quote."""
    return re.compile("|".join([re.escape(line_marker), re.escape("/*")] +
                               [re.escape(q) for q in quotes]))


def lexed_comments(text, line_marker, rust=False):
    """(line number, text) for every comment line of a C or SQL file.

    A small lexer: it skips string literals ('...' in SQL with '' as the
    escape; "..." and '...' in C with backslash escapes) and yields the
    text of each line-marker comment and each line of a block comment,
    whether the comment opens its line or follows code on it.
    """
    c_like = line_marker == "//"
    i, n, line = 0, len(text), 1
    char_lit = re.compile(r"'(?:\\.[^']*|[^\\'])'")
    opener = _openers(line_marker, ("'", '"') if c_like else ("'",))
    while i < n:
        ch = text[i]
        if text.startswith(line_marker, i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            yield line, text[i:j].strip()
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            for k, part in enumerate(text[i:j].split("\n")):
                yield line + k, part.strip()
            line += text.count("\n", i, j)
            i = j
        elif rust and ch == "'" and not char_lit.match(text, i):
            i += 1                              # a lifetime, not a literal
        elif ch == "'" or (c_like and ch == '"'):
            j = i + 1
            while j < n:
                if c_like and text[j] == "\\":
                    j += 2
                    continue
                if not c_like and text[j] == "'" and text.startswith("''", j):
                    j += 2
                    continue
                if text[j] == ch:
                    break
                j += 1
            line += text.count("\n", i, j + 1)
            i = j + 1
        else:
            # Nothing opens here: skip to where something can.
            m = opener.search(text, i + 1)
            j = m.start() if m else n
            line += text.count("\n", i, j)
            i = j


def sql_comment_on_bodies(text):
    """(line number, text) for each line of every COMMENT ON ... IS body.

    The body is one string literal or several adjacent ones ('' escapes a
    quote; an E prefix is allowed).  A COMMENT ON inside a -- or block
    comment is skipped, as is IS NULL.
    """
    masked = mask_sql_comments(text)
    for m in COMMENT_ON.finditer(masked):
        i = m.end()
        while True:
            while i < len(text) and text[i] in " \t\r\n":
                i += 1
            j = i + 1 if text[i:i + 1] in ("E", "e") and text[i + 1:i + 2] == "'" else i
            if text[j:j + 1] != "'":
                break
            k = j + 1
            while k < len(text):
                if text[k] == "'":
                    if text.startswith("''", k):
                        k += 2
                        continue
                    break
                k += 1
            first = text.count("\n", 0, j) + 1
            for n, part in enumerate(text[j + 1:k].split("\n")):
                yield first + n, part.strip()
            i = k + 1


def mask_sql_comments(text):
    """The text with -- and block comments blanked (newlines kept), so a
    COMMENT ON a comment mentions is not taken for a statement."""
    out = list(text)
    for_lines = lexed_spans(text, "--")
    for a, b in for_lines:
        for x in range(a, b):
            if out[x] != "\n":
                out[x] = " "
    return "".join(out)


def lexed_spans(text, line_marker):
    """(start, end) of each comment in a C or SQL text, strings skipped."""
    c_like = line_marker == "//"
    i, n = 0, len(text)
    opener = _openers(line_marker, ("'", '"') if c_like else ("'",))
    while i < n:
        ch = text[i]
        if text.startswith(line_marker, i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            yield i, j
            i = j
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            yield i, j
            i = j
        elif ch == "'" or (c_like and ch == '"'):
            j = i + 1
            while j < n:
                if c_like and text[j] == "\\":
                    j += 2
                    continue
                if not c_like and text.startswith("''", j):
                    j += 2
                    continue
                if text[j] == ch:
                    break
                j += 1
            i = j + 1
        else:
            m = opener.search(text, i + 1)
            i = m.start() if m else n


def c_message_strings(text):
    """(line number, text) for each string literal among the arguments of a
    message call (elog, errmsg, errdetail, errhint and their kin)."""
    spans = list(lexed_spans(text, "//"))
    comment_at = set()
    for a, b in spans:
        comment_at.update((a, ))
    starts = sorted(a for a, _ in spans)
    import bisect
    for m in MESSAGE_CALL.finditer(text):
        k = bisect.bisect_right(starts, m.start()) - 1
        if k >= 0 and spans[k][0] <= m.start() < spans[k][1]:
            continue                        # the call is named in a comment
        i, depth = m.end(), 1
        while i < len(text) and depth:
            ch = text[i]
            if ch in "([{":
                depth += 1
            elif ch in ")]}":
                depth -= 1
            elif ch == "'" :
                j = i + 1
                while j < len(text) and text[j] != "'":
                    j += 2 if text[j] == "\\" else 1
                i = j
            elif ch == '"':
                j = i + 1
                while j < len(text) and text[j] != '"':
                    j += 2 if text[j] == "\\" else 1
                yield text.count("\n", 0, i) + 1, text[i + 1:j]
                i = j
            elif text.startswith("/*", i):
                j = text.find("*/", i + 2)
                i = len(text) if j < 0 else j + 1
            elif text.startswith("//", i):
                j = text.find("\n", i)
                i = len(text) if j < 0 else j
            i += 1


def message_texts(rel, text):
    """User-facing strings of a file: COMMENT ON bodies, message formats."""
    suffix = Path(rel).suffix
    if suffix in SQL_EXTS and rel.startswith(COMMENT_ON_ROOTS):
        return sql_comment_on_bodies(text)
    if suffix in C_EXTS and rel.startswith(MESSAGE_ROOTS):
        return c_message_strings(text)
    return iter(())


def python_comments(text):
    """(line number, text) for each comment and docstring line."""
    lines = text.splitlines()
    try:
        tree = ast.parse(text)
    except SyntaxError:
        tree = None
    if tree is not None:
        for node in ast.walk(tree):
            if isinstance(node, (ast.Module, ast.FunctionDef,
                                 ast.AsyncFunctionDef, ast.ClassDef)):
                body = node.body
                if (body and isinstance(body[0], ast.Expr)
                        and isinstance(body[0].value, ast.Constant)
                        and isinstance(body[0].value.value, str)):
                    d = body[0].value
                    for ln in range(d.lineno, (d.end_lineno or d.lineno) + 1):
                        if 1 <= ln <= len(lines):
                            yield ln, lines[ln - 1].strip()
    try:
        for t in tokenize.generate_tokens(io.StringIO(text).readline):
            if t.type == tokenize.COMMENT:
                yield t.start[0], t.string
    except (tokenize.TokenError, IndentationError, SyntaxError):
        for n, raw in enumerate(lines, 1):
            if raw.strip().startswith("#"):
                yield n, raw.strip()


def comments(path, text):
    ext = path.suffix
    lines = text.splitlines()
    if ext == ".py":
        return python_comments(text)
    if ext in C_EXTS:
        return lexed_comments(text, "//")
    if ext in RUST_EXTS:
        return lexed_comments(text, "//", rust=True)
    if ext in SQL_EXTS:
        return lexed_comments(text, "--")
    if ext in HASH_EXTS or path.name in ("Dockerfile", "Makefile", ".gitignore") \
            or (not ext and lines and lines[0].startswith("#!")):
        return marker_comments(lines, "#")
    return iter(())


# A Markdown link target, and a path quoted in backticks that names a file
# under .internal/ (a bare mention of the directory is prose).
LINK_TARGET = re.compile(r"\]\(\s*<?([^)\s>]+)")
QUOTED_INTERNAL = re.compile(r"`(?:\.\./)*\.internal/[^`\s]+`")


def private_target(rel, target):
    """True when a link from rel resolves to a path the public copy drops."""
    if re.match(r"^[a-z][a-z0-9+.-]*:|^#|^/", target, re.I):
        return False
    path = os.path.normpath(os.path.join(os.path.dirname(rel), target.split("#")[0]))
    return path == ".internal" or path.startswith(".internal/") \
        or excluded(path, mirror_excludes())


def markdown_findings(rel, text):
    fenced = False
    for n, raw in enumerate(text.splitlines(), 1):
        if CITATION.search(raw) and not KEEP.search(raw):
            yield f"{rel}:{n}: [citation] {raw.strip()}"
            continue
        if raw.lstrip().startswith("```"):
            fenced = not fenced
            continue
        if fenced or KEEP.search(raw):
            continue
        if QUOTED_INTERNAL.search(raw) \
                or any(private_target(rel, t) for t in LINK_TARGET.findall(raw)):
            yield f"{rel}:{n}: [private-link] {raw.strip()}"


def work_order_lines(rel):
    try:
        text = (ROOT / rel).read_text(encoding="utf-8")
    except (UnicodeDecodeError, OSError):
        return
    for n, raw in enumerate(text.splitlines(), 1):
        if WORK_ORDER.search(raw) and not KEEP.search(raw):
            yield n, raw


def findings(rel):
    path = ROOT / rel
    try:
        text = path.read_text(encoding="utf-8")
    except (UnicodeDecodeError, OSError):
        return
    if path.suffix in MARKDOWN_EXTS:
        yield from markdown_findings(rel, text)
        return
    lines = text.splitlines()
    exempt = set()
    for n, raw in enumerate(lines, 1):
        if KEEP.search(raw):
            exempt.add(n)
            if not raw.strip().lstrip("#-/* ").startswith("keep-id"):
                continue
            # alone on its line: the comment block that follows is exempt
            m = n + 1
            while m <= len(lines) and lines[m - 1].strip().startswith(("#", "--", "//", "*", "/*")):
                exempt.add(m)
                m += 1
    seen = set()
    for n, body in comments(path, text):
        if n in exempt or n in seen:
            continue
        seen.add(n)
        for cls, pat in (("citation", CITATION), ("history", HISTORY), ("perf", PERF),
                         ("label", LABEL)):
            if cls == "label" and not rel.startswith(LABEL_ROOTS):
                continue
            if pat.search(body):
                yield f"{rel}:{n}: [{cls}] {body}"
                break
    for n, body in message_texts(rel, text):
        if n in exempt or n in seen:
            continue
        for cls, pat in (("citation", CITATION), ("history", HISTORY), ("perf", PERF),
                         ("label", LABEL), ("label", MESSAGE_LABEL)):
            if pat.search(body):
                seen.add(n)
                yield f"{rel}:{n}: [{cls}] {body}"
                break


def main(argv):
    count_only = "--count" in argv
    paths = [a for a in argv if not a.startswith("--")]
    tracked = subprocess.run(["git", "ls-files", "--"] + paths, cwd=ROOT,
                             capture_output=True, text=True, check=True).stdout.split("\n")
    excludes = mirror_excludes()
    total = 0

    def report(line):
        nonlocal total
        total += 1
        if not count_only:
            print(line)

    for rel in tracked:
        if not rel:
            continue
        if excluded(rel, excludes):
            continue
        if PRIVATE.search(rel):
            report(f"{rel}: [unpublished] the public copy would carry it")
            continue
        seen = set()
        if not (rel.startswith(SKIP_PREFIXES) and Path(rel).suffix not in MARKDOWN_EXTS):
            for line in findings(rel):
                seen.add(int(line.split(":")[1]))
                report(line)
        if rel.startswith(("sql/extension/versions/", "scripts/check_comment_hygiene.py")) \
                or (rel.startswith(RECORDS) and Path(rel).suffix not in MARKDOWN_EXTS):
            continue
        for n, raw in work_order_lines(rel):
            if n not in seen:
                report(f"{rel}:{n}: [citation] {raw.strip()}")
    if count_only:
        print(total)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
