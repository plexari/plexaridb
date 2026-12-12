#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""check_specs.py -- the specs tree is well formed, by its own grammar.

specs/GRAMMAR.md is the grammar; this is its check, standard library only.
Every file under specs/ ending in .md, except specs/artifacts/, is a spec
document: front matter between two `---` lines, then markdown.  The check
refuses, naming the file and the reference:

  duplicate-id      an id two files (or two headings) declare
  orphan-ac         an acceptance criterion whose requirement does not exist
  unresolved-id     an id named in front matter or an @mention nobody declares
  unresolved-comp   a #Component or depends_on naming no declared component
  duplicate-comp    a component two blueprints declare
  dangling-link     an artifact:// or code:// link to a file that does not exist
  front-matter      front matter missing, unterminated or outside the subset
  enum              a status, provenance, tier or confidence outside its set
  needs-cycle       work orders whose needs form a cycle
  prefix            a requirement prefix not in specs/prefixes.toml
  placeholder       a placeholder id (XXX) on the tree
  insight-fields    an insight with no scope or no evidence
  landed-open       a work order still draft or active after a commit under
                    its Work-Order trailer changed files outside specs/,
                    with no "## Remaining" section saying what is left (read
                    from git; skipped where the history is not there)

Usage: check_specs.py [ROOT]   (ROOT defaults to the repository root)
Exit 0 with "check-specs: OK ..." or 1 with one line per finding.
"""

from __future__ import annotations

import os
import re
import subprocess
import sys
import tomllib

# ---------------------------------------------------------------- ids

ID_FORMS = (
    ("ac", re.compile(r"AC-[A-Z0-9]{2,8}-\d{3}\.\d{1,2}")),
    ("req", re.compile(r"REQ-[A-Z0-9]{2,8}-\d{3}")),
    ("wo", re.compile(r"WO-(?:\d{1,6}|XXX)")),
    ("adr", re.compile(r"ADR-\d{3}")),
    ("ins", re.compile(r"INS-\d{3}")),
    ("ov", re.compile(r"OV-[A-Z-]{1,32}")),
    ("bp", re.compile(r"BP-[A-Z0-9-]{1,32}")),
)
DOC_TYPES = {"wo": "wo", "adr": "decision", "ov": "overview", "bp": "blueprint",
             "ins": "insight"}
MENTION = re.compile(r"(?<![\w@.-])@([A-Z][A-Z0-9]*(?:-[A-Z0-9]+)+(?:\.\d{1,2})?)")
COMPONENT_MENTION = re.compile(r"(?<![\w#&])#([A-Za-z][A-Za-z0-9_]*)")
REQ_HEADING = re.compile(r"^(REQ-[A-Z0-9]{2,8}-\d{3})\s*(?::\s*(.*))?$")
AC_ITEM = re.compile(r"^(AC-[A-Z0-9]{2,8}-\d{3}\.\d{1,2})\s*:?\s*")
LINK = re.compile(r"\]\(\s*<?((?:artifact|code)://[^)\s>]*)>?(?:\s+\"[^\"]*\")?\s*\)"
                  r"|<((?:artifact|code)://[^>\s]*)>")

ENUMS = {
    "status": {"draft", "active", "done", "deprecated"},
    "provenance": {"authored", "generated", "imported"},
    "tier": {"overview", "feature", "technical"},
    "confidence": {"high", "med", "low"},
}
# Front-matter keys naming other ids, by document type.
REFERENCE_KEYS = {
    "requirement": ("supports",),
    "decision": ("supersedes",),
    "blueprint": ("refines", "implements", "motivated_by"),
    "wo": ("traces", "driven_by"),
}


def kind_of(ident: str) -> str | None:
    for kind, pat in ID_FORMS:
        if pat.fullmatch(ident):
            return kind
    return None


def is_placeholder(ident: str) -> bool:
    kind = kind_of(ident)
    if kind in ("req", "ac"):
        return ident.split("-")[1] == "XXX"
    return ident in ("BP-XXX", "WO-XXX")


# ---------------------------------------------------------- front matter

class FrontMatterError(Exception):
    pass


_PLAIN_BAD_START = set("[]{}#&*!|>'\"%@`,?:-")


def _scalar(text: str, where: str) -> str:
    """One scalar: a double- or single-quoted string, or a plain one."""
    text = text.strip()
    if not text:
        raise FrontMatterError(f"{where}: empty value")
    if text[0] == '"':
        if len(text) < 2 or text[-1] != '"':
            raise FrontMatterError(f"{where}: unterminated string")
        body = text[1:-1]
        out, i = [], 0
        while i < len(body):
            c = body[i]
            if c == "\\":
                if i + 1 >= len(body):
                    raise FrontMatterError(f"{where}: trailing backslash")
                nxt = body[i + 1]
                out.append({"n": "\n", "t": "\t", '"': '"', "\\": "\\", "/": "/"}.get(nxt))
                if out[-1] is None:
                    raise FrontMatterError(f"{where}: unknown escape \\{nxt}")
                i += 2
                continue
            if c == '"':
                raise FrontMatterError(f"{where}: stray quote")
            out.append(c)
            i += 1
        return "".join(out)
    if text[0] == "'":
        if len(text) < 2 or text[-1] != "'":
            raise FrontMatterError(f"{where}: unterminated string")
        body = text[1:-1]
        if re.search(r"(?<!')'(?!')", body.replace("''", "")):
            raise FrontMatterError(f"{where}: stray quote")
        return body.replace("''", "'")
    if text[0] in _PLAIN_BAD_START and not (text[0] == "-" and len(text) > 1 and text[1] != " "):
        raise FrontMatterError(f"{where}: a value may not start with {text[0]!r}")
    if ": " in text or text.endswith(":") or " #" in text:
        raise FrontMatterError(f"{where}: quote a value holding ': ' or ' #'")
    return text


def _flow_list(text: str, where: str) -> list[str]:
    inner = text.strip()[1:-1]
    items, cur, quote = [], [], None
    for c in inner:
        if quote:
            cur.append(c)
            if c == quote:
                quote = None
        elif c in "\"'":
            quote = c
            cur.append(c)
        elif c == ",":
            items.append("".join(cur))
            cur = []
        elif c in "[]{}":
            raise FrontMatterError(f"{where}: nested collection")
        else:
            cur.append(c)
    if quote:
        raise FrontMatterError(f"{where}: unterminated string")
    tail = "".join(cur)
    if tail.strip() or items:
        items.append(tail)
    if items and not items[-1].strip():
        items.pop()  # a trailing comma
    return [_scalar(i, where) for i in items]


def split_front_matter(text: str) -> tuple[dict, str, int]:
    """(meta, body, the body's first line number).  The subset: `key: scalar`,
    `key: [a, b]`, and `key:` followed by `  - item` lines; a fenced
    component block's `name:` / `depends_on:` read the same way."""
    lines = text.split("\n")
    if not lines or lines[0].strip() != "---":
        raise FrontMatterError("the file does not begin with front matter")
    end = None
    for i in range(1, len(lines)):
        if lines[i].strip() in ("---", "..."):
            end = i
            break
    if end is None:
        raise FrontMatterError("unterminated front matter")
    meta = parse_mapping(lines[1:end], "front matter")
    if not isinstance(meta.get("id"), str):
        raise FrontMatterError("front matter must name an 'id'")
    return meta, "\n".join(lines[end + 1:]), end + 2


def parse_mapping(lines: list[str], where: str) -> dict:
    meta: dict = {}
    key = None
    for n, raw in enumerate(lines, 1):
        line = raw.rstrip()
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        loc = f"{where} line {n}"
        if "\t" in line[: len(line) - len(line.lstrip())]:
            raise FrontMatterError(f"{loc}: tab indentation")
        m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*):(?:\s+(.*))?$", line)
        if m:
            key = m.group(1)
            if key in meta:
                raise FrontMatterError(f"{loc}: duplicate key {key}")
            value = (m.group(2) or "").strip()
            if not value:
                meta[key] = None
            elif value.startswith("["):
                if not value.endswith("]"):
                    raise FrontMatterError(f"{loc}: unterminated list")
                meta[key] = _flow_list(value, loc)
            else:
                meta[key] = _scalar(value, loc)
            continue
        m = re.match(r"^\s+-\s+(.*)$", line) or re.match(r"^-\s+(.*)$", line)
        if m and key is not None and (meta[key] is None or isinstance(meta[key], list)):
            if meta[key] is None:
                meta[key] = []
            meta[key].append(_scalar(m.group(1), loc))
            continue
        raise FrontMatterError(f"{loc}: not `key: value` or a list item: {line.strip()[:60]!r}")
    return meta


def as_list(value) -> list[str]:
    if value is None:
        return []
    if isinstance(value, list):
        return value
    return [value]


# --------------------------------------------------------------- markdown

FENCE_OPEN = re.compile(r"^(\s*)(`{3,}|~{3,})\s*([^`\s]*)")
HEADING = re.compile(r"^\s{0,3}(#{1,6})(?:\s+(.*?))?(?:\s+#+)?\s*$")
BULLET = re.compile(r"^\s*[-*+]\s+(.*)$")
ORDERED = re.compile(r"^\s*\d{1,9}[.)]\s+(.*)$")


def strip_code_spans(block: str) -> str:
    """Drop inline code spans: a run of n backticks to the next run of n."""
    out, i = [], 0
    while i < len(block):
        if block[i] == "`":
            j = i
            while j < len(block) and block[j] == "`":
                j += 1
            run = block[i:j]
            k = j
            close = -1
            while k < len(block):
                if block[k] == "`":
                    m = k
                    while m < len(block) and block[m] == "`":
                        m += 1
                    if m - k == len(run):
                        close = m
                        break
                    k = m
                else:
                    k += 1
            if close < 0:
                out.append(run)
                i = j
            else:
                out.append(" ")
                i = close
        else:
            out.append(block[i])
            i += 1
    return "".join(out)


def parse_body(body: str, doc_type: str):
    """(requirement ids, ac ids, components [(name, deps)], id mentions,
    component mentions, links) of one document's body."""
    reqs, acs, comps, mentions, cmentions, links = [], [], [], [], [], []
    lines = body.split("\n")
    prose: list[str] = []
    in_list = False
    code_prev = False
    i = 0
    while i < len(lines):
        m = FENCE_OPEN.match(lines[i])
        if m:
            marker = m.group(2)
            info = m.group(3)
            j = i + 1
            content = []
            while j < len(lines):
                c = re.match(r"^\s*(`{3,}|~{3,})\s*$", lines[j])
                if c and c.group(1)[0] == marker[0] and len(c.group(1)) >= len(marker):
                    break
                content.append(lines[j])
                j += 1
            if doc_type == "blueprint" and info in ("component", "model"):
                try:
                    fields = parse_mapping(content, f"{info} block")
                except FrontMatterError:
                    fields = {}
                name = fields.get("name")
                if isinstance(name, str):
                    comps.append((name, [d for d in as_list(fields.get("depends_on"))
                                         if isinstance(d, str)]))
            prose.append("")
            i = j + 1
            continue
        # An indented code block: four columns in, after a blank line,
        # outside a list (inside one the indent is the item's content).
        line = lines[i].expandtabs(4)
        bullet = BULLET.match(line)
        if bullet or ORDERED.match(line):
            in_list = True
        elif line.strip() and not line.startswith(" "):
            in_list = False
        if (not in_list and line.startswith("    ") and line.strip()
                and (i == 0 or not lines[i - 1].strip() or code_prev)):
            prose.append("")
            code_prev = True
            i += 1
            continue
        code_prev = False
        # An acceptance criterion opens a bullet item, or a paragraph
        # inside one.
        if doc_type == "requirement":
            start = None
            if bullet:
                start = bullet.group(1)
            elif in_list and line.startswith(" ") and (i == 0 or not lines[i - 1].strip()):
                start = line
            if start is not None:
                a = AC_ITEM.match(start.strip())
                if a:
                    acs.append(a.group(1))
        prose.append(lines[i])
        i += 1

    # Paragraph blocks (blank-line separated), so a code span may span lines.
    block: list[str] = []

    def flush():
        if not block:
            return
        text = strip_code_spans("\n".join(block))
        text = re.sub(r"<!--.*?-->", " ", text, flags=re.S)
        for line in text.split("\n"):
            h = HEADING.match(line)
            if h:
                level = len(h.group(1))
                heading = (h.group(2) or "").strip()
                if level == 2 and doc_type == "requirement":
                    r = REQ_HEADING.match(heading)
                    if r:
                        reqs.append(r.group(1))
                line = heading
            for lm in LINK.finditer(line):
                links.append(lm.group(1) or lm.group(2))
            scan = re.sub(r"\]\([^)]*\)", "]", line)
            mentions.extend(mm.group(1) for mm in MENTION.finditer(scan))
            cmentions.extend(mm.group(1) for mm in COMPONENT_MENTION.finditer(scan))
        block.clear()

    for line in prose:
        if not line.strip():
            flush()
        else:
            block.append(line)
    flush()
    return reqs, acs, comps, mentions, cmentions, links


# ------------------------------------------------------------------ check

def has_remaining(body: str) -> bool:
    """Does the body hold a level-2 section whose heading starts with
    "Remaining" and that has a line of text?  Fenced code is not read."""
    inside = fenced = False
    for line in body.split("\n"):
        if re.match(r"^\s*(`{3,}|~{3,})", line):
            fenced = not fenced
            continue
        if fenced:
            continue
        if re.match(r"^#{1,2}\s", line):
            inside = re.match(r"^##\s+Remaining\b", line) is not None
        elif inside and line.strip():
            return True
    return False


def landed_commits(root: str, orders: set[str]) -> dict[str, str] | None:
    """For each of `orders`, the newest commit in HEAD's history that carries
    its Work-Order trailer and changes a file outside specs/ (abbreviated
    hash), or None when the history cannot be read.

    The history cannot be read, and the caller skips the rule, when git is
    not installed, `root` is not the top of a git checkout (an exported
    tree, a tree nested in another repository), the checkout has no commit,
    or it is a shallow clone, whose missing commits would hide a trailer
    for one reader and show it to another.  A merge commit is not counted:
    the commits it merges carry the trailers."""
    env = {k: v for k, v in os.environ.items()
           if k not in ("GIT_DIR", "GIT_INDEX_FILE", "GIT_WORK_TREE")}

    def git(*args: str) -> str | None:
        try:
            r = subprocess.run(["git", "-C", root, *args], capture_output=True,
                               text=True, env=env, check=False)
        except OSError:
            return None
        return r.stdout if r.returncode == 0 else None

    top = git("rev-parse", "--show-toplevel")
    if top is None or os.path.realpath(top.strip()) != os.path.realpath(root):
        return None
    if (git("rev-parse", "--is-shallow-repository") or "").strip() != "false":
        return None
    log = git("log", "--no-merges",
              "--format=%h%x09%(trailers:key=Work-Order,valueonly,separator=%x20)", "HEAD")
    if log is None:
        return None
    found: dict[str, str] = {}
    files: dict[str, bool] = {}
    for line in log.splitlines():
        commit, _, trailer = line.partition("\t")
        named = set(re.findall(r"WO-\d{1,6}", trailer)) & orders - set(found)
        if not named:
            continue
        if commit not in files:
            names = git("diff-tree", "--no-commit-id", "--name-only", "-r", "--root", commit)
            if names is None:
                return None
            files[commit] = any(n and not n.startswith("specs/") for n in names.splitlines())
        if files[commit]:
            for order in named:
                found[order] = commit
    return found


def main(argv: list[str]) -> int:
    root = os.path.abspath(argv[1] if len(argv) > 1 else
                           os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    specs = os.path.join(root, "specs")
    findings: set[tuple[str, str, str]] = set()

    def find(rule: str, path: str, ref: str) -> None:
        findings.add((rule, path, ref))

    try:
        with open(os.path.join(specs, "prefixes.toml"), "rb") as f:
            prefixes = set(tomllib.load(f).get("prefixes", {}))
    except (OSError, tomllib.TOMLDecodeError) as exc:
        print(f"check-specs: FAIL -- specs/prefixes.toml: {exc}")
        return 1

    paths = []
    for d, dirs, files in os.walk(specs):
        dirs.sort()
        rel = os.path.relpath(d, root).replace(os.sep, "/")
        if rel == "specs/artifacts" or rel.startswith("specs/artifacts/"):
            continue
        for f in sorted(files):
            if f.endswith(".md") and not (rel == "specs" and f == "GRAMMAR.md"):
                paths.append(f"{rel}/{f}")
    paths.sort()

    docs = []
    bodies: dict[str, str] = {}
    for path in paths:
        with open(os.path.join(root, path), encoding="utf-8") as f:
            text = f.read().replace("\r\n", "\n")
        try:
            meta, body, _ = split_front_matter(text)
        except FrontMatterError as exc:
            find("front-matter", path, str(exc))
            continue
        doc_id = meta["id"]
        doc_type = DOC_TYPES.get(kind_of(doc_id) or "", "requirement")
        parsed = parse_body(body, doc_type)
        docs.append((path, doc_id, doc_type, meta, parsed))
        bodies[path] = body

    declared: dict[str, list[str]] = {}
    components: dict[str, list[str]] = {}

    def declare(ident: str, path: str) -> None:
        declared.setdefault(ident, []).append(path)
        if is_placeholder(ident):
            find("placeholder", path, ident)
        elif kind_of(ident) in ("req", "ac"):
            prefix = ident.split("-")[1]
            if prefix not in prefixes:
                find("prefix", path, prefix)

    for path, doc_id, doc_type, meta, (reqs, acs, comps, *_r) in docs:
        declare(doc_id, path)
        if doc_type in ("blueprint", "wo") and is_placeholder(doc_id):
            find("placeholder", path, doc_id)
        for key, allowed in ENUMS.items():
            value = meta.get(key)
            if value is not None and value not in allowed:
                find("enum", path, f"{key}={value}")
        if doc_type == "insight":
            for key in ("scope", "evidence"):
                if not as_list(meta.get(key)):
                    find("insight-fields", path, key)
        for r in reqs:
            declare(r, path)
        for a in acs:
            declare(a, path)
        for name, _deps in comps:
            components.setdefault(name, []).append(path)
    for ident, where in declared.items():
        for path in where[:-1]:
            find("duplicate-id", path, ident)
    for name, where in components.items():
        for path in where[:-1]:
            find("duplicate-comp", path, name)

    wo_docs = {d[1]: d for d in docs if d[2] == "wo"}
    insights = {d[1] for d in docs if d[2] == "insight"}
    needs: dict[str, list[str]] = {}
    for path, doc_id, doc_type, meta, (reqs, acs, comps, mentions, cmentions, links) in docs:
        for key in REFERENCE_KEYS.get(doc_type, ()):
            for target in as_list(meta.get(key)):
                if target not in declared:
                    find("unresolved-id", path, target)
        if doc_type == "wo":
            for target in as_list(meta.get("needs")):
                if target not in wo_docs:
                    find("unresolved-id", path, target)
                else:
                    needs.setdefault(doc_id, []).append(target)
            for target in as_list(meta.get("emits")):
                if target not in insights:
                    find("unresolved-id", path, target)
        for a in acs:
            if "REQ-" + a[3:].split(".")[0] not in declared:
                find("orphan-ac", path, a)
        for _name, deps in comps:
            for dep in deps:
                if dep not in components:
                    find("unresolved-comp", path, dep)
        for ident in mentions:
            if ident not in declared:
                find("unresolved-id", path, ident)
        for name in cmentions:
            if name not in components:
                find("unresolved-comp", path, name)
        for raw in links:
            scheme, _, rest = raw.partition("://")
            target = rest.partition("#")[0]
            full = os.path.join(specs, "artifacts", target) if scheme == "artifact" \
                else os.path.join(root, target)
            if not target or ".." in target.split("/") or not os.path.isfile(full):
                find("dangling-link", path, raw)

    in_cycle = set()
    for start in sorted(needs):
        stack, seen = list(needs[start]), set()
        while stack:
            node = stack.pop()
            if node == start:
                in_cycle.add(start)
                break
            if node in seen:
                continue
            seen.add(node)
            stack.extend(needs.get(node, ()))
    for wo in sorted(in_cycle):
        find("needs-cycle", wo_docs[wo][0], wo)

    # An order whose fix has landed but which was never closed reads as open
    # work.  An order that lands in several commits says what is left in a
    # "## Remaining" section, and drops the section when it closes.
    open_orders = {wo for wo, d in wo_docs.items()
                   if d[3].get("status") in ("draft", "active") and not has_remaining(bodies[d[0]])}
    landed = landed_commits(root, open_orders) if open_orders else {}
    for wo, commit in (landed or {}).items():
        find("landed-open", wo_docs[wo][0],
             f"commit {commit} landed work under this order, which is still "
             f"{wo_docs[wo][3].get('status')}: close it, or list what is left under a "
             f"\"## Remaining\" heading")
    history = "" if landed is not None else \
        "; landed-open not checked, no git history to read here"

    if findings:
        for rule, path, ref in sorted(findings, key=lambda f: (f[1], f[0], f[2])):
            print(f"check-specs: {rule}: {path}: {ref}")
        print(f"check-specs: FAIL -- {len(findings)} finding(s) in {len(docs)} documents "
              f"(the grammar: specs/GRAMMAR.md)")
        return 1
    print(f"check-specs: OK -- {len(docs)} documents, {len(declared)} ids, "
          f"{len(components)} components{history}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
