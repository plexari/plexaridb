#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-bolt-thread-state.sh -- every piece of process-wide state in the
# Bolt server says how its sessions may touch it.
#
# THE CLASS
#
# The Bolt server serves every connection from one process, on several
# threads.  State kept for the whole process and written for one session --
# a refusal, an encoding flag, a role, a credential -- is read by the next
# session that looks: one client's state reaches another.  The compiler
# refuses a data race; it does not refuse a value meant for one session kept
# where every session reads it.
#
# THE RULE (bolt/src/*.rs)
#
# 1. Every `static` is listed in STATE with its class, and a listed one that
#    is gone is removed from the list:
#      atomic   its type is a std::sync::atomic type
#      startup  set once, before any connection is served: it is a
#               OnceLock written (.set) only in the function its entry names,
#               and that function is called only from main.rs's serve or
#               main
# 2. No `static mut` and no thread_local!: a thread is not a session.
# 3. `unsafe` appears only in the functions UNSAFE lists, each with why.
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import re, subprocess, sys

# name -> (file, class, the one writer for a startup entry)
STATE = {
    "LEVEL": ("bolt/src/log.rs", "atomic", None),
    "CONNECTOR": ("bolt/src/pgtls.rs", "startup", "install"),
}
# (file, function) -> why it is unsafe
UNSAFE = {
    ("bolt/src/main.rs", "unsafe_umask"):
        "umask(2) takes and returns a mode and touches nothing else; called only by bind_unix "
        "at start, before any connection",
}

files = [f for f in subprocess.check_output(["git", "ls-files", "bolt/src"], text=True).split()
         if f.endswith(".rs")]
LIT = re.compile(r'r#*"(?:.|\n)*?"#*|"(?:\\.|[^"\\])*"|\'(?:\\.|[^\'\\])\'|/\*.*?\*/|//[^\n]*', re.S)


def strip(src):
    return LIT.sub(lambda m: re.sub(r"[^\n]", " ", m.group(0)), src)


def enclosing(text, pos):
    # definitions only: an extern block's declarations end in ';'
    fns = [m for m in re.finditer(r"\bfn\s+(\w+)[^;{]*\{", text) if m.start() < pos]
    return fns[-1].group(1) if fns else None


bad = []
seen = set()
texts = {}
for f in files:
    raw = open(f, encoding="utf-8").read()
    t = strip(raw)
    texts[f] = t
    ln = lambda pos: t.count("\n", 0, pos) + 1
    for m in re.finditer(r"\bstatic\s+mut\b", t):
        bad.append(f"{f}:{ln(m.start())}: a static mut")
    for m in re.finditer(r"\bthread_local!", t):
        bad.append(f"{f}:{ln(m.start())}: thread_local! state")
    for m in re.finditer(r"^\s*(?:pub(?:\([^)]*\))?\s+)?static\s+([A-Z_][A-Z0-9_]*)\s*:\s*([^=]+)=",
                         t, re.M):
        name, ty = m.group(1), m.group(2).strip()
        seen.add(name)
        entry = STATE.get(name)
        if not entry or entry[0] != f:
            bad.append(f"{f}:{ln(m.start())}: static {name} is not classified in STATE")
            continue
        _, cls, writer = entry
        if cls == "atomic" and not re.match(r"(std::sync::atomic::)?Atomic\w+$", ty):
            bad.append(f"{f}:{ln(m.start())}: static {name} is listed atomic and is {ty}")
        if cls == "startup":
            if not ty.startswith("OnceLock<"):
                bad.append(f"{f}:{ln(m.start())}: static {name} is listed startup and is not a OnceLock")
    for m in re.finditer(r"\bunsafe\b", t):
        fn = enclosing(t, m.start())
        if (f, fn) not in UNSAFE:
            bad.append(f"{f}:{ln(m.start())}: unsafe in {fn}, which UNSAFE does not list")

for name, (f, cls, writer) in STATE.items():
    if name not in seen:
        bad.append(f"STATE lists {name} ({f}), which is gone: remove it")
        continue
    if cls != "startup":
        continue
    t = texts.get(f, "")
    for m in re.finditer(r"\b" + name + r"\s*\.\s*(set|get_or_init|get_mut|take)\s*\(", t):
        fn = enclosing(t, m.start())
        if m.group(1) != "set" or fn != writer:
            bad.append(f"{f}: {name}.{m.group(1)} in {fn}; only {writer} sets it")
    # the writer is called only at start
    mod = f.rsplit("/", 1)[1][:-3]
    for g, t2 in texts.items():
        for m in re.finditer(r"\b(?:" + mod + r"::)?" + writer + r"\s*\(", t2):
            if re.search(r"fn\s*$", t2[max(0, m.start() - 8):m.start()]):
                continue
            fn = enclosing(t2, m.start())
            if g != "bolt/src/main.rs" or fn not in ("serve", "main"):
                bad.append(f"{g}: {writer} (which sets {name}) is called in {fn}, not at start")
for (f, fn) in UNSAFE:
    if not re.search(r"\bfn\s+" + fn + r"\b", texts.get(f, "")):
        bad.append(f"UNSAFE lists {fn} ({f}), which is gone: remove it")

if not files:
    bad.append("no bolt/src/*.rs files: the rule checks nothing")
if bad:
    print("check-bolt-thread-state: process-wide state a session could leave for another:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-bolt-thread-state: ok ({len(STATE)} statics classified, {len(UNSAFE)} unsafe function)")
PY
