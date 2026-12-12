#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-store-subxact-marks.sh -- a subtransaction's rollback can always take
# back what it staged.
#
# THE CLASS
#
# The graph store stages a transaction's writes in backend memory and
# publishes them at commit.  A subtransaction (SAVEPOINT, a PL/pgSQL
# EXCEPTION block) records a watermark when it starts, and its abort trims
# the staging back to it.  The callbacks that do both are registered the
# first time a backend uses the store, so a subtransaction that began
# before then has no watermark unless the registration gives it one:
# without it, its ROLLBACK TO trims nothing, and the commit publishes a
# node insert, update or delete, or a property version, that was rolled
# back.  An array of watermarks grown without initialising its slots has
# the same effect through garbage.
#
# THE RULE (C sources under src/engine, src/services, src/query and
# src/runtime)
#
# 1. A subtransaction callback that keeps per-level state (it handles
#    SUBXACT_EVENT_START_SUB) is registered by a function that gives every
#    level already open its watermark: it reads
#    GetCurrentTransactionNestLevel() and loops over the levels up to it.
#    (Registering at library load is not enough: without
#    shared_preload_libraries the library loads on first use, which can be
#    inside a savepoint.)
# 2. In graph_store.c, every function that adds to the staging (increments
#    gs_staged_count) calls gs_register_callbacks() before it does.
# 3. The function that grows gs_staged_marks gives each new slot "no
#    watermark" (-1).
# 4. gs_subxact_callback writes the current level's watermark at
#    SUBXACT_EVENT_START_SUB and reads it at SUBXACT_EVENT_ABORT_SUB, and
#    gs_xact_callback clears every watermark at commit and at abort and
#    refuses the commit when an abort found no watermark
#    (gs_staged_mark_missing);
# 5. every action gs_xact_callback takes at XACT_EVENT_COMMIT on state of
#    the file's own (a pending drop of the store or of a database) is
#    level-tracked: its condition tests a variable gs_subxact_callback
#    hands to the parent at SUBXACT_EVENT_COMMIT_SUB and clears at
#    SUBXACT_EVENT_ABORT_SUB, so a drop a savepoint rolled back does not
#    unlink the store at COMMIT;
# 6. a function that empties the staging inside a transaction (a TRUNCATE)
#    lowers the open levels' watermarks with it (gs_staged_marks_lower);
#    the resets at transaction end and at a new transaction's first stage
#    are exempt.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob
import re
import sys


def strip_comments(code):
    code = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), code, flags=re.S)
    return re.sub(r"//[^\n]*", "", code)


def functions(src):
    out = {}
    for m in re.finditer(r"^([a-z_][a-z0-9_]*)\s*\(", src, re.M):
        brace = src.find("\n{", m.end())
        semi = src.find(";", m.end())
        if brace < 0 or (0 <= semi < brace):
            continue
        i, depth = brace + 2, 1
        while i < len(src) and depth:
            depth += {"{": 1, "}": -1}.get(src[i], 0)
            i += 1
        out[m.group(1)] = (src.count("\n", 0, m.start()) + 1, src[m.start():i])
    return out


bad = []
files = []
for d in ("src/engine", "src/services", "src/query", "src/runtime"):
    files += sorted(glob.glob(f"{d}/**/*.c", recursive=True))
sources = {f: strip_comments(open(f, encoding="utf-8", errors="replace").read()) for f in files}
funcs = {f: functions(s) for f, s in sources.items()}

# 1. per-level subtransaction state is back-filled at registration
seen_start_sub = 0
for f, fs in funcs.items():
    for name, (line, body) in fs.items():
        for m in re.finditer(r"RegisterSubXactCallback\(\s*(\w+)", body):
            cb = m.group(1)
            cb_body = next((b for ff in funcs.values() for n, (_, b) in ff.items() if n == cb), None)
            if cb_body is None:
                bad.append(f"{f}:{line}: {name} registers {cb}, whose body was not found")
                continue
            if "SUBXACT_EVENT_START_SUB" not in cb_body:
                continue
            seen_start_sub += 1
            if "GetCurrentTransactionNestLevel()" not in body or \
                    not re.search(r"for\s*\([^;]*;\s*\w+\s*<=\s*\w+", body):
                bad.append(f"{f}:{line}: {name} registers {cb}, which keeps a watermark per "
                           "level, without giving the levels already open theirs")
if seen_start_sub == 0:
    bad.append("no subtransaction callback that handles SUBXACT_EVENT_START_SUB was found: "
               "the rule matches nothing")

GS = "src/engine/csr/graph_store.c"
gs = funcs.get(GS, {})
# 2. every staging site registers before it stages
stagers = 0
for name, (line, body) in gs.items():
    inc = re.search(r"gs_staged_count\s*(\+\+|\+=)", body)
    if not inc:
        continue
    stagers += 1
    reg = body.find("gs_register_callbacks()")
    if reg < 0 or reg > inc.start():
        bad.append(f"{GS}:{line}: {name} stages without registering the callbacks first "
                   "(gs_register_callbacks)")
if stagers == 0:
    bad.append(f"{GS}: no function adds to the staging: the rule matches nothing")

# 3. the watermark array's new slots hold none
growers = [(n, l, b) for n, (l, b) in gs.items()
           if re.search(r"gs_staged_marks\s*=\s*(MemoryContextAlloc|repalloc)", b)]
if not growers:
    bad.append(f"{GS}: the function that grows gs_staged_marks was not found")
for name, line, body in growers:
    if not re.search(r"gs_staged_marks\[\w+\]\s*=\s*-1", body):
        bad.append(f"{GS}:{line}: {name} grows gs_staged_marks without marking the new "
                   "slots as holding no watermark (-1)")

# 4. the callbacks read and write the current level's watermark, and clear them
sub = gs.get("gs_subxact_callback", (0, ""))[1]
start = re.search(r"case\s+SUBXACT_EVENT_START_SUB:(.*?)break;", sub, re.S)
abort = re.search(r"case\s+SUBXACT_EVENT_ABORT_SUB:(.*?)(case\s+\w+:|default:)", sub, re.S)
if not start or not re.search(r"gs_staged_marks\[level\]\s*=", start.group(1)):
    bad.append(f"{GS}: gs_subxact_callback does not record the current level's watermark "
               "at SUBXACT_EVENT_START_SUB")
if not abort or "gs_staged_marks[level]" not in abort.group(1) or \
        "gs_staged_mark_missing" not in abort.group(1):
    bad.append(f"{GS}: gs_subxact_callback does not trim to the current level's watermark "
               "at SUBXACT_EVENT_ABORT_SUB, or does not flag an abort that finds none")
xact = gs.get("gs_xact_callback", (0, ""))[1]
if xact.count("gs_staged_marks_clear()") < 2:
    bad.append(f"{GS}: gs_xact_callback does not clear the watermarks at both commit and abort")
pre = re.search(r"case\s+XACT_EVENT_PRE_COMMIT:(.*?)gs_publish_staged\(\)", xact, re.S)
if not pre or not re.search(r"if\s*\(\s*gs_staged_mark_missing\s*\).*?ereport\(\s*ERROR", pre.group(1), re.S):
    bad.append(f"{GS}: gs_xact_callback publishes without refusing a commit whose "
               "subtransaction abort found no watermark")

# 5. what COMMIT acts on is level-tracked
statics = set(re.findall(r"^static\s+[A-Za-z_][\w\s\*]*?\b(gs_\w+)\s*(?:=|;|\[)",
                         sources.get(GS, ""), re.M))
commit_sub = re.search(r"case\s+SUBXACT_EVENT_COMMIT_SUB:(.*?)break;", sub, re.S)
abort_all = re.search(r"case\s+SUBXACT_EVENT_ABORT_SUB:(.*?)break;\s*\n\s*(case|default)", sub, re.S)
tracked = {v for v in statics
           if commit_sub and abort_all and re.search(rf"\b{v}\b", commit_sub.group(1))
           and re.search(rf"\b{v}\b", abort_all.group(1))}
commit = re.search(r"case\s+XACT_EVENT_COMMIT:(.*?)break;", xact, re.S)
actions = 0
for m in re.finditer(r"\bif\s*\(", commit.group(1) if commit else ""):
    i, depth, body = m.end(), 1, commit.group(1)
    while i < len(body) and depth:
        depth += {"(": 1, ")": -1}.get(body[i], 0)
        i += 1
    cond = body[m.end():i - 1]
    used = {v for v in statics if re.search(rf"\b{v}\b", cond)}
    if not used:
        continue
    actions += 1
    if not (used & tracked):
        bad.append(f"{GS}: gs_xact_callback acts at COMMIT on {', '.join(sorted(used))}, which "
                   "gs_subxact_callback does not hand to the parent at COMMIT_SUB and clear "
                   "at ABORT_SUB")
if actions == 0:
    bad.append(f"{GS}: no action on the file's own state found in gs_xact_callback's COMMIT "
               "branch: the rule matches nothing")

# 6. a mid-transaction emptying of the staging lowers the watermarks
EXEMPT_RESETS = {"gs_discard_staged", "gs_publish_staged", "delta_append", "gs_staged_reserve"}
for name, (line, body) in gs.items():
    if name in EXEMPT_RESETS or not re.search(r"gs_staged_count\s*=\s*0\s*;", body):
        continue
    if "gs_staged_marks_lower(" not in body:
        bad.append(f"{GS}:{line}: {name} empties the staging without lowering the open "
                   "levels' watermarks (gs_staged_marks_lower)")

if bad:
    print("check-store-subxact-marks: a subtransaction's rollback may not take back what it staged:")
    print("\n".join("  " + b for b in bad))
    print("Give every open level its watermark when the callbacks are registered, register")
    print("before staging, keep the watermarks initialised and lowered with the staging, and")
    print("track the level of any state COMMIT acts on (src/engine/csr/graph_store.c).")
    sys.exit(1)
print(f"check-store-subxact-marks: {seen_start_sub} per-level subtransaction callback(s) back-fill "
      f"the open levels; {stagers} staging site(s) register first; the watermarks are initialised, "
      f"cleared and lowered with the staging; {actions} COMMIT action(s) on level-tracked state")
PY
