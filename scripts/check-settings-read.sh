#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-settings-read.sh -- every plexaridb.* setting is read by something.
#
# THE CLASS
#
# A setting registered with a description of what it controls, and read
# by nothing, misleads: an operator who sets it to rule something out is
# told by its description that something changed, and nothing did.
#
# THE RULE
#
#  1. For every DefineCustom*Variable("plexaridb.<name>", ...) under src/,
#     the C variable it binds is read somewhere outside its declaration and
#     its registration, or the setting is read by name ("plexaridb.<name>"
#     or 'plexaridb.<name>' in the C, the SQL, the enterprise tree or the
#     Bolt server: current_setting, GetConfigOption).
#  2. The scan finds at least 150 registrations (a moved file fails it).
#
# Pass a repository root to check another tree.  Exit 0 when clean, 1
# otherwise.
set -uo pipefail
cd "${1:-$(dirname "${BASH_SOURCE[0]}")/..}"

python3 -I - <<'PY'
import glob, os, re, sys

# the real source trees; src/cypher, src/bolt and src/apoc are build cruft
C_DIRS = ("src/engine", "src/services", "src/query", "src/runtime", "src/include")


def files(patterns):
    out = []
    for p in patterns:
        out += [f for f in glob.glob(p, recursive=True) if os.path.isfile(f)]
    return sorted(set(out))


def strip_c(t):
    t = re.sub(r"/\*.*?\*/", " ", t, flags=re.S)
    return re.sub(r"//[^\n]*", "", t)


cfiles = files([d + "/**/*.c" for d in C_DIRS] + [d + "/**/*.h" for d in C_DIRS])
ctext = {f: strip_c(open(f, encoding="utf-8", errors="replace").read()) for f in cfiles}
other = {}
for f in files(["sql/**/*.sql", "enterprise/**/*.sql", "enterprise/**/*.c", "bolt/**/*.rs"]):
    t = open(f, encoding="utf-8", errors="replace").read()
    other[f] = strip_c(t) if f.endswith((".c", ".rs")) else re.sub(r"--[^\n]*", "", t)


def call_args(t, i):
    """The argument text of the call whose '(' is at or after i, strings blanked."""
    j = t.index("(", i)
    d, k = 0, j
    while k < len(t):
        c = t[k]
        if c == '"':
            k += 1
            while t[k] != '"':
                k += 2 if t[k] == "\\" else 1
        elif c == "(":
            d += 1
        elif c == ")":
            d -= 1
            if d == 0:
                break
        k += 1
    return re.sub(r'"(?:\\.|[^"\\])*"', '""', t[j:k + 1]), k


regs = []
for f, t in ctext.items():
    for m in re.finditer(r'DefineCustom\w+Variable\s*\(\s*"(plexaridb\.[\w.]+)"', t):
        args, end = call_args(t, m.start())
        v = re.search(r"&\s*(\w+)", args)
        regs.append((m.group(1), v.group(1) if v else None, f, m.start(), end))

bad = []
if len(regs) < 150:
    bad.append(f"found {len(regs)} plexaridb.* registrations; expected at least 150 "
               "(a moved file? update this check)")
for name, var, f, start, end in sorted(regs):
    read = False
    if var:
        for g, t in ctext.items():
            for mm in re.finditer(r"\b" + re.escape(var) + r"\b", t):
                if g == f and start <= mm.start() <= end:
                    continue    # the registration
                line = t[t.rfind("\n", 0, mm.start()) + 1:t.find("\n", mm.end())]
                if re.match(r"\s*(?:(?:extern|static|PGDLLIMPORT|const)\s+)*"
                            r"(?:bool|int|double|float|char\s*\*|const\s+char\s*\*)\s+"
                            + re.escape(var) + r"\b", line):
                    continue    # a declaration or definition
                read = True
                break
            if read:
                break
    if not read:
        lit = re.compile(re.escape('"' + name + '"') + "|" + re.escape("'" + name + "'"))
        for g, t in list(ctext.items()) + list(other.items()):
            for mm in lit.finditer(t):
                if g == f and abs(mm.start() - start) < 64:
                    continue    # its own registration
                read = True
                break
            if read:
                break
    if not read:
        bad.append(f"{f}: {name} is registered and read by nothing (its variable "
                   f"{var or '?'} and its name); remove it, or wire it to what it says")

if bad:
    print("check-settings-read: a setting promises what nothing does:")
    for x in bad:
        print("  " + x)
    sys.exit(1)
print(f"check-settings-read: ok ({len(regs)} settings, each read)")
PY
