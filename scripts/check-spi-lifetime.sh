#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-spi-lifetime.sh -- nothing a function allocates in its SPI
# connection's memory is read or freed after it calls SPI_finish.
#
# THE CLASS
#
# SPI_connect makes the connection's procedure context current, and every
# SPI_execute leaves it current again; SPI_finish deletes it.  A palloc,
# pstrdup, construct_array, heap_form_tuple or tuple descriptor made while
# it is current and used after SPI_finish reads freed memory -- usually
# still intact, so tests pass -- and a pfree of it frees it twice: past
# 8 kB a chunk is its own malloc block, and glibc aborts the backend, so
# a large enough input lets any role crash the server.  The same holds
# for a set-returning function that switches to its multi-call context
# and only then connects: SPI_connect switches away from it, so the state
# the later calls read is freed with the connection.  A related mistake
# is a string freed and then formatted into the error the block raises,
# which prints bytes from freed memory.
#
# THE RULE
#
# 1. In every C function under src/engine, src/services, src/query
# and src/runtime: a variable or field assigned from an
# allocator while SPI's context is current -- after SPI_connect or an SPI
# execution, with no MemoryContextSwitchTo out of it since -- is not read,
# returned or freed after the SPI_finish that closes that connection.  An
# SPI_finish on an early exit (its block then returns or raises) does not
# close the connection for the code after the block.  Allocating with
# SPI_palloc, MemoryContextAlloc(<context saved before SPI_connect>, ...),
# SPI_datumTransfer or SPI_copytuple, or copying out before SPI_finish,
# satisfies it.  The allocators are PostgreSQL's that allocate in the
# current context (a DirectFunctionCall's result among them), and each
# function of the same file that returns what palloc gave it.  A datum
# from SPI_getbinval counts too: a by-reference one points into the
# result table; take a by-value one with DatumGetXxx() before SPI_finish.
# SPI_tuptable is not read after the SPI_finish that closes the outermost
# connection, before another opens.
#
# 2. After pfree(x), no ereport or elog in the rest of x's block formats x
# before x is assigned again.  An ERROR frees the memory anyway: free a
# message's argument after the message, or not at all.
#
# A site the text cannot judge is listed in ALLOWED below with its class;
# an entry the sources no longer produce fails the check, so the list
# cannot go stale.
#
# KNOWN LIMITS: control flow is read as text order -- an SPI_finish
# followed by return, a raise or goto is an early exit, one followed by
# break or continue is not; an allocator in another file is not followed (a helper there that pallocs under its
# caller's connection is the caller's site, found only by the sweep in
# test/tap/perl/AlgoSweep.pm); a pointer that reaches the use
# through another variable is not followed.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - "$@" <<'PY'
import glob
import os
import re
import sys

ROOTS = ["src/engine", "src/services", "src/query", "src/runtime"]

# path:function:lvalue -> class.  Each class says why the text misleads.
ALLOWED = {
}

ALLOC = (
    r"palloc|palloc0|palloc_extended|palloc_array|palloc0_array|palloc_object|palloc0_object|"
    r"pstrdup|pnstrdup|psprintf|text_to_cstring|TextDatumGetCString|"
    r"cstring_to_text|cstring_to_text_with_len|SPI_getvalue|SPI_fname|"
    r"construct_array|construct_md_array|construct_array_builtin|"
    r"CreateTupleDescCopy|CreateTupleDescCopyConstr|CreateTemplateTupleDesc|"
    r"heap_form_tuple|heap_copytuple|makeStringInfo|JsonbValueToJsonb|"
    r"quote_literal_cstr|format_type_be|cypher_make_jsonb_\w+|"
    r"SPI_getbinval|DirectFunctionCall\d+\w*"
)
SPI_EXEC = re.compile(
    r"\bSPI_(?:execute\w*|exec\w*|cursor_fetch|cursor_move|cursor_open\w*|"
    r"prepare\w*|scroll_cursor_\w+)\s*\(")
EXIT = re.compile(
    r"\breturn\b|\bPG_RETURN_\w+|\bSRF_RETURN_\w+|\bPDB_SRF_RETURN_EMPTY\b|"
    r"\bgoto\b|\bPG_RE_THROW\b|\bReThrowError\b|\bereport\s*\(\s*(?:ERROR|FATAL|PANIC)\b|"
    r"\belog\s*\(\s*(?:ERROR|FATAL|PANIC)\b")


def strip(src):
    """Comments and literals to spaces; offsets and newlines kept."""
    out, i, n = list(src), 0, len(src)
    while i < n:
        c = src[i]
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            for k in range(i, j):
                if out[k] != "\n":
                    out[k] = " "
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            for k in range(i, j):
                out[k] = " "
            i = j
        elif c in "\"'":
            j = i + 1
            while j < n and src[j] != c:
                j += 2 if src[j] == "\\" else 1
            for k in range(i + 1, min(j, n)):
                if out[k] != "\n":
                    out[k] = " "
            i = j + 1
        else:
            i += 1
    return "".join(out)


def match_brace(t, i):
    """t[i] == '{'; the index just past its partner."""
    depth = 0
    for j in range(i, len(t)):
        if t[j] == "{":
            depth += 1
        elif t[j] == "}":
            depth -= 1
            if depth == 0:
                return j + 1
    return len(t)


FUNC = re.compile(r"^(?:static\s+|inline\s+|extern\s+)*[\w\s\*]*?\b(\w+)\s*\(([^;{}]*)\)\s*\{",
                  re.M)


def functions(t):
    for m in FUNC.finditer(t):
        name = m.group(1)
        if name in ("if", "while", "for", "switch", "return", "sizeof"):
            continue
        start = m.end() - 1
        yield name, m.start(), start, match_brace(t, start)


def enclosing_block(t, lo, pos):
    """Bounds of the innermost brace block in t[lo:] holding pos."""
    depth, opens = 0, []
    for j in range(lo, pos):
        if t[j] == "{":
            opens.append(j)
        elif t[j] == "}" and opens:
            opens.pop()
    if not opens:
        return None
    o = opens[-1]
    return o, match_brace(t, o)


def early_exit(t, body_lo, pos):
    """An SPI_finish whose block, or whose unbraced if, then exits."""
    end = t.find(";", pos)
    rest_line = t[end + 1:t.find("\n", end + 1)]
    if EXIT.search(rest_line):
        return True
    blk = enclosing_block(t, body_lo, pos)
    if blk is None:
        return False
    o, c = blk
    if o <= body_lo:
        return False
    tail = t[end + 1:c - 1]
    # Only the block's own statements: a nested block ends the statement
    # that heads it, and a semicolon inside parentheses (a for header)
    # ends none.
    stmts, cur, depth, paren = [], [], 0, 0
    for ch in tail:
        if ch == "{":
            if depth == 0:
                stmts.append("".join(cur))
                cur = []
            depth += 1
        elif ch == "}":
            depth -= 1
        elif depth:
            continue
        elif ch == "(":
            paren += 1
            cur.append(ch)
        elif ch == ")":
            paren -= 1
            cur.append(ch)
        elif ch == ";" and paren == 0:
            stmts.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    stmts.append("".join(cur))
    # An exit that is itself a statement of the block, not the body of an
    # unbraced if, else or loop (`if (...) elog(ERROR, ...)` is no exit).
    for stmt in stmts:
        s = stmt.strip()
        if re.match(r"(?:if|else|for|while|switch|case|default)\b", s):
            continue
        if EXIT.search(s):
            return True
    return False


def file_allocators(t):
    """Same-file functions returning a pointer that palloc gave them."""
    names = set()
    for name, head, lo, hi in functions(t):
        sig = t[head:lo]
        if "*" not in sig.split(name)[0]:
            continue
        body = t[lo:hi]
        if re.search(r"\bSPI_palloc\b|\bpdb_spi_palloc_huge\b|\bMemoryContextAlloc\w*\b|\bMemoryContextSwitchTo\b", body):
            continue
        if re.search(r"\breturn\s+(?:\([\w\s\*]+\)\s*)?(?:" + ALLOC + r")\s*\(", body):
            names.add(name)
            continue
        for r in re.finditer(r"\breturn\s+(\w+)\s*;", body):
            v = r.group(1)
            if re.search(r"\b" + v + r"\s*=\s*\(?[\w\s\*]*\)?\s*(?:" + ALLOC + r")\s*\(", body):
                names.add(name)
                break
    return names


DECL = re.compile(r"^(?:(?:const|static|volatile|struct|unsigned|signed|register)\s+)*"
                  r"[A-Za-z_]\w*(?:\s+|\s*\*+\s*)\**\s*[A-Za-z_]\w*")


def own_statements(block):
    """A block's own statements, nested blocks cut out."""
    stmts, cur, depth, paren = [], [], 0, 0
    for ch in block:
        if ch == "{":
            if depth == 0:
                stmts.append("".join(cur))
                cur = []
            depth += 1
        elif ch == "}":
            depth -= 1
        elif depth:
            continue
        elif ch == "(":
            paren += 1
            cur.append(ch)
        elif ch == ")":
            paren -= 1
            cur.append(ch)
        elif ch == ";" and paren == 0:
            stmts.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    stmts.append("".join(cur))
    return stmts


def out_of_scope(body, var, pos, finish):
    """var is declared in a block holding pos that closes before finish."""
    opens = []
    for j in range(0, pos):
        if body[j] == "{":
            opens.append(j)
        elif body[j] == "}" and opens:
            opens.pop()
    for o in reversed(opens):
        c = match_brace(body, o)
        if c > finish:
            return False
        for s in own_statements(body[o + 1:pos + len(var) + 64]):
            s = s.strip()
            m = DECL.match(s)
            if m is None or re.match(r"(?:return|else|goto|case)\b", s):
                continue
            # The declarators, from the first declared name on.
            first = re.search(r"[A-Za-z_]\w*$", m.group(0))
            declarators = "," + s[first.start():]
            if re.search(r",[\s\*]*" + re.escape(var) + r"\s*(?:=|,|\[|$)", declarators):
                return True
    return False


ASSIGN_LV = r"([A-Za-z_]\w*(?:\s*(?:->|\.)\s*\w+)*(?:\s*\[[^\]=;]*\])?)"


def check_function(path, t, name, lo, hi, helpers):
    body = t[lo:hi]
    alloc_re = re.compile(
        ASSIGN_LV + r"\s*=\s*(?:\([\w\s\*]+\)\s*)?(?:" + ALLOC +
        ("|" + "|".join(map(re.escape, sorted(helpers))) if helpers else "") +
        r")\s*\(")
    init_re = re.compile(r"\b(?:initStringInfo)\s*\(\s*&\s*(\w+(?:\s*(?:->|\.)\s*\w+)*)\s*\)")
    if "SPI_connect" not in body or "SPI_finish" not in body:
        return []

    # Events in text order.
    events = []
    for m in re.finditer(r"\bSPI_connect\w*\s*\(", body):
        events.append((m.start(), "connect", None))
    for m in SPI_EXEC.finditer(body):
        events.append((m.start(), "exec", None))
    for m in re.finditer(r"\bSPI_finish\s*\(", body):
        kind = "early" if early_exit(t, lo, lo + m.start()) else "finish"
        events.append((m.start(), kind, None))
    for m in re.finditer(r"(?:(\w+)\s*=\s*)?MemoryContextSwitchTo\s*\(\s*([^)]*?)\s*\)", body):
        events.append((m.start(), "switch", (m.group(1), m.group(2))))
    for m in alloc_re.finditer(body):
        events.append((m.start(), "alloc", (re.sub(r"\s+", "", m.group(1)), m.end())))
    for m in init_re.finditer(body):
        events.append((m.start(), "alloc", (re.sub(r"\s+", "", m.group(1)), m.end())))
    events.sort(key=lambda e: e[0])

    findings = []
    depth = 0              # open connections, nested ones counted
    in_spi = False
    saved_spi = []         # in_spi before each open connection
    back_to_spi = set()    # variables holding SPI's context (a switch's result)
    allocs = []
    for i, (pos, kind, arg) in enumerate(events):
        if kind == "connect":
            saved_spi.append(in_spi)
            depth, in_spi = depth + 1, True
        elif kind == "exec" and depth:
            in_spi = True
        elif kind == "finish" and depth:
            depth -= 1
            in_spi = saved_spi.pop()
        elif kind == "switch" and depth:
            saved, target = arg
            if saved and in_spi:
                back_to_spi.add(saved)
            in_spi = target in back_to_spi
        elif kind == "alloc" and depth and in_spi:
            allocs.append((i, pos, arg, depth))

    # SPI_tuptable after the finish that closes the outermost connection,
    # before another opens: the table went with the connection.
    level = 0
    for i, (pos, kind, arg) in enumerate(events):
        if kind == "connect":
            level += 1
        elif kind == "finish" and level:
            level -= 1
            if level == 0:
                nxt = [p for p, k, _ in events[i + 1:] if k == "connect"]
                stop = nxt[0] if nxt else len(body)
                u = re.search(r"\bSPI_tuptable\b", body[pos:stop])
                if u:
                    line = body.count("\n", 0, pos + u.start()) + t.count("\n", 0, lo) + 1
                    aline = body.count("\n", 0, pos) + t.count("\n", 0, lo) + 1
                    findings.append((path, name, "SPI_tuptable", aline, line))

    for i, pos, (lv, after), d in allocs:
        base = re.sub(r"\[.*", "", lv)
        # The SPI_finish that closes the connection this was allocated in.
        level, f = d, None
        for p2, k2, _ in events[i + 1:]:
            if k2 == "connect":
                level += 1
            elif k2 == "finish":
                level -= 1
                if level < d:
                    f = p2
                    break
        if f is None:
            continue
        if "->" not in base and "." not in base and \
                out_of_scope(body, base, pos, f):
            continue
        seg = body[f:]
        pat = re.compile(r"(?<![\w>.])" + re.escape(base).replace(r"\-\>", r"\s*->\s*")
                         .replace(r"\.", r"\s*\.\s*") + r"(?![\w])")
        for u in pat.finditer(seg):
            # A fresh assignment, or a fresh initStringInfo, ends the old
            # value's life.
            nxt = seg[u.end():u.end() + 3]
            if re.match(r"\s*=(?!=)", nxt) or \
                    re.search(r"initStringInfo\s*\(\s*&\s*$", seg[max(0, u.start() - 24):u.start()]):
                break
            line = body.count("\n", 0, f + u.start()) + t.count("\n", 0, lo) + 1
            aline = body.count("\n", 0, pos) + t.count("\n", 0, lo) + 1
            findings.append((path, name, base, aline, line))
            break
    return findings


def freed_then_formatted(path, t):
    """A pfree(x) followed, in its block, by an error or log call that
    formats x before x is assigned again."""
    hits = []
    for m in re.finditer(r"\bpfree\s*\(\s*([A-Za-z_]\w*(?:\s*(?:->|\.)\s*\w+)*)\s*\)\s*;", t):
        v = re.sub(r"\s+", "", m.group(1))
        j, depth = m.end(), 0
        while j < len(t):
            if t[j] == "{":
                depth += 1
            elif t[j] == "}":
                if depth == 0:
                    break
                depth -= 1
            j += 1
        seg = t[m.end():j]
        pat = r"(?<![\w>.])" + re.escape(v).replace(r"\-\>", r"\s*->\s*") + r"(?!\w)"
        again = re.search(pat + r"\s*=(?!=)", seg)
        limit = again.start() if again else len(seg)
        for e in re.finditer(r"\b(?:ereport|elog)\s*\(", seg[:limit]):
            k, d = e.end(), 1
            while k < len(seg) and d:
                d += {"(": 1, ")": -1}.get(seg[k], 0)
                k += 1
            if re.search(pat, seg[e.end():k]):
                hits.append((path, v, t.count("\n", 0, m.start()) + 1,
                             t.count("\n", 0, m.end() + e.start()) + 1))
                break
    return hits


def sources(root_dir):
    files = []
    for r in ROOTS:
        files += glob.glob(os.path.join(root_dir, r, "**", "*.c"), recursive=True)
    return sorted(files)


root_dir = sys.argv[1] if len(sys.argv) > 1 else "."
found = []
freed = []
for path in sources(root_dir):
    raw = open(path, errors="replace").read()
    t = strip(raw)
    helpers = file_allocators(t)
    rel = os.path.relpath(path, root_dir)
    for name, head, lo, hi in functions(t):
        found += check_function(rel, t, name, lo, hi, helpers)
    freed += freed_then_formatted(rel, t)

seen_keys = set()
bad = []
for path, func, lv, aline, uline in found:
    key = f"{path}:{func}:{lv}"
    seen_keys.add(key)
    if key in ALLOWED:
        continue
    if lv == "SPI_tuptable":
        bad.append(f"  {path}:{uline}: {func}: SPI_tuptable is read after the SPI_finish "
                   f"at line {aline}")
    else:
        bad.append(f"  {path}:{aline}: {func}: {lv} is allocated while SPI's context is "
                   f"current and used at line {uline}, after SPI_finish")

for path, v, fline, eline in freed:
    bad.append(f"  {path}:{fline}: {v} is freed, then formatted into the message at "
               f"line {eline}")

stale = sorted(k for k in ALLOWED if k not in seen_keys)
if bad or stale:
    if bad:
        print("check-spi-lifetime: freed memory read after it is freed:")
        print("\n".join(bad))
        print("Allocate it with SPI_palloc or in a context saved before SPI_connect,")
        print("or copy it out before SPI_finish; free a message's argument only after")
        print("the message (an ERROR frees it anyway).")
    if stale:
        print("check-spi-lifetime: allowlist entries the sources no longer produce:")
        print("\n".join("  " + k for k in stale))
    sys.exit(1)
print(f"check-spi-lifetime: no SPI-context allocation used after SPI_finish, "
      f"no freed string formatted into a message ({len(ALLOWED)} classified)")
PY
