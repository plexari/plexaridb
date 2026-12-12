#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-server-file-reads.sh -- a file a statement names is opened only for
# a role that may read the server's files.
#
# THE CLASS
#
# The extension's C code opens files as the server's operating-system
# user, so PostgreSQL's own checks on server files (COPY FROM a file,
# pg_read_file) do not apply to it.  A LOAD CSV or LOAD JSONL that opens
# the path the statement names with no check of its own lets a role
# holding only EXECUTE on pdb_cypher read the server's filesystem, under
# any allowed_operations and any scope.
#
# THE RULE
#
# Over the tracked C sources, a file open is any call of AllocateFile,
# fopen, OpenTransientFile(Perm), PathNameOpenFile(Perm),
# BasicOpenFile(Perm), open, AllocateDir or opendir.
# 1. Under src/query (statement execution) every file open is preceded,
#    in its function, by load_require_read_server_files(), and that check
#    refuses in a confined session (pdb_session_confined: a scope setting,
#    or row security confining the role) and asks
#    has_privs_of_role(GetUserId(), ROLE_PG_READ_SERVER_FILES), as COPY
#    FROM a file does.
# 2. Elsewhere, a file open whose path is not a string literal is in a
#    function (or a file) listed below with the reason its path is the
#    extension's own, not one a caller names.  A new open of a computed
#    path fails until it checks the privilege or is listed; a listed entry
#    that no longer opens a computed path fails as stale.
# 3. The projection files' reason holds: plexaridb.projection_dir is
#    registered PGC_SUSET or stricter (any role could otherwise make the server write
#    and remove files in any directory it can), and the two path helpers
#    and the build entry check the name (validate_projection_name) before
#    a path is made.
#
# KNOWN LIMITS: a path that reaches a listed function from a caller is
# trusted by the listing's reason; an open through a wrapper the pattern
# does not name is not seen.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

# file -> reason, for files whose every computed open is the extension's own
REVIEWED_FILES = {
    "src/engine/csr/graph_journal.c":
        "the journal, blob and redo files under the store directory, named "
        "by database oid and sequence",
    "src/engine/csr/graph_store.c":
        "the store files under the store directory, named by database and "
        "graph oid",
    "src/engine/csr/graph_store_segment.c":
        "the store's segment files, at paths graph_store.c builds",
    "src/engine/csr/projection_store.c":
        "the projection files, named by database oid and a checked projection "
        "name in the directory plexaridb.projection_dir gives, which only a "
        "superuser sets (held below)",
}
# file:function -> reason
REVIEWED_FUNCS = {
    "src/engine/storage/graph_analytics.c:get_container_memory_limit_mb":
        "a fixed list of cgroup files",
}
GUARD = "load_require_read_server_files"
OPEN = re.compile(r"(?<![\w.>])(AllocateFile|fopen|OpenTransientFile|OpenTransientFilePerm|"
                  r"PathNameOpenFile|PathNameOpenFilePerm|BasicOpenFile|BasicOpenFilePerm|"
                  r"open|AllocateDir|opendir)\s*\(\s*")
FUNC = re.compile(r"^([A-Za-z_][A-Za-z0-9_]*)\s*\([^;{]*?\)\s*\{", re.M)


def strip(src):
    """Blank comments, keeping line numbers and string literals."""
    out, i, n = [], 0, len(src)
    while i < n:
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
            i = j
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
            i = j
        elif src[i] == '"':
            j = i + 1
            while j < n and src[j] != '"':
                j += 2 if src[j] == "\\" else 1
            out.append(src[i:j + 1])
            i = j + 1
        else:
            out.append(src[i])
            i += 1
    return "".join(out)


def enclosing(funcs, text, pos):
    best = None
    for m in funcs:
        if m.start() <= pos:
            best = m
    if best is None:
        return None, 0
    return best.group(1), best.end() - 1


files = subprocess.run(["git", "ls-files", "src/*.c"], capture_output=True,
                       text=True, check=True).stdout.split()
bad = []
seen_files, seen_funcs = set(), set()
guard_body = None
for path in files:
    text = strip(open(path).read())
    funcs = list(FUNC.finditer(text))
    for m in funcs:
        if m.group(1) == GUARD:
            end = text.find("\n}", m.end())
            guard_body = text[m.end():end]
    for m in OPEN.finditer(text):
        line = text.count("\n", 0, m.start()) + 1
        name, body_at = enclosing(funcs, text, m.start())
        computed = not text[m.end():m.end() + 1] == '"'
        if path.startswith("src/query/"):
            if text.find(GUARD + "(", body_at, m.start()) < 0:
                bad.append(f"{path}:{line}: {name} opens a file with no "
                           f"{GUARD}() before it: a statement's path needs "
                           "pg_read_server_files, as COPY FROM a file does")
            continue
        if not computed:
            continue
        if path in REVIEWED_FILES:
            seen_files.add(path)
            continue
        key = f"{path}:{name}"
        if key in REVIEWED_FUNCS:
            seen_funcs.add(key)
            continue
        bad.append(f"{path}:{line}: {name} opens a computed path ({m.group(1)}); "
                   f"check the server-file privilege ({GUARD}) or list it here "
                   "with the reason the path is the extension's own")

if guard_body is None:
    bad.append(f"src/query: {GUARD}() is gone; LOAD's file opens rest on it")
elif not re.search(r"has_privs_of_role\s*\(\s*GetUserId\s*\(\s*\)\s*,\s*"
                   r"ROLE_PG_READ_SERVER_FILES\s*\)", guard_body):
    bad.append(f"src/query: {GUARD}() must ask has_privs_of_role(GetUserId(), "
               "ROLE_PG_READ_SERVER_FILES)")
if guard_body is not None and not re.search(r"\bpdb_session_confined\s*\(\s*\)", guard_body):
    bad.append(f"src/query: {GUARD}() must refuse in a confined session "
               "(pdb_session_confined): a server file is outside every scope")
PROJ = "src/engine/csr/projection_store.c"
proj = strip(open(PROJ).read())
m = re.search(r'"plexaridb\.projection_dir"(.*?)\);', proj, re.S)
if not m or not re.search(r"\bPGC_(SUSET|SIGHUP|POSTMASTER)\b", m.group(1)):
    bad.append(f"{PROJ}: plexaridb.projection_dir must be PGC_SUSET or stricter (SIGHUP, "
               "POSTMASTER): the server writes and removes files in that directory")
for fn in ("projection_live_path", "projection_tmp_path", "projection_store_build"):
    fm = re.search(r"^" + fn + r"\s*\([^;{]*?\)\s*\{(.*?)^\}", proj, re.S | re.M)
    body = fm.group(1) if fm else ""
    v = body.find("validate_projection_name(")
    sn = body.find("snprintf(")
    op = re.search(r"projection_(tmp|live)_path\s*\(|\bopen\s*\(", body)
    first = min([x for x in (sn, op.start() if op else -1) if x >= 0], default=len(body))
    if not fm or v < 0 or v > first:
        bad.append(f"{PROJ}: {fn} must call validate_projection_name() before it "
                   "makes a path from the name")
for f in sorted(set(REVIEWED_FILES) - seen_files):
    bad.append(f"{f}: listed in REVIEWED_FILES but opens no computed path (stale entry)")
for k in sorted(set(REVIEWED_FUNCS) - seen_funcs):
    bad.append(f"{k}: listed in REVIEWED_FUNCS but opens no computed path (stale entry)")

if bad:
    print("check-server-file-reads: a file may be opened for a role that cannot read server files:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-server-file-reads: OK")
PY
