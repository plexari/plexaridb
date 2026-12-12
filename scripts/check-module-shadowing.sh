#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-module-shadowing.sh -- a function is defined in one place.
#
# THE CLASS
#
# The install script runs the files of sql/extension/ first and the default
# module directories of sql/modules/ after them
# (tools/build_extension_sql.sh), and scripts/load_runtime_modules.sh runs
# module files over a database that already has the extension (the optional
# modules, a developer's reload).  Either way a module that defines a
# function sql/extension/ already defines replaces it: the module's copy is
# the one that runs, and a fix made to the extension's copy is dead code
# while the suite stays green.  Two module files that define one name race
# the same way -- the later file wins.
#
# THE RULE
#
# A function, procedure or aggregate name is defined in at most one
# place: sql/extension/ (one place, whichever of its files), or one file
# of sql/modules/.  Overloads of a name live in that same place: a
# module-only overload of an extension function belongs in the extension
# file that defines the name.  The same argument list defined twice in
# one module file fails too.
#
# Definitions are read from code: comments and single-quoted literals are
# blanked, and dollar-quoted bodies are read as code, so a definition
# inside a DO block counts and one quoted in advisory text does not.
#
# No name is excepted.  The index and trigger comparison after it is a
# separate rule over the tables both trees still define.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${1:-$ROOT}"

python3 -I - <<'PY'
import collections, glob, re, sys

EXT = "sql/extension/"

def code(s):
    """The text with comments removed, single-quoted literals blanked and
    dollar-quote delimiters dropped (the body between them is code).
    Line breaks inside a blanked literal are kept, so line numbers hold."""
    out = []
    i, n = 0, len(s)
    while i < n:
        c = s[i]
        if s.startswith("--", i):
            j = s.find("\n", i)
            i = n if j < 0 else j
            continue
        if s.startswith("/*", i):
            depth, j = 1, i + 2
            while j < n and depth:
                if s.startswith("/*", j):
                    depth, j = depth + 1, j + 2
                elif s.startswith("*/", j):
                    depth, j = depth - 1, j + 2
                else:
                    j += 1
            out.append(" " + "\n" * s.count("\n", i, j))
            i = j
            continue
        if c == "'":
            # E'...' takes backslash escapes; a plain literal only ''.
            escapes = i > 0 and s[i - 1] in "eE" and (i < 2 or not (s[i - 2].isalnum() or s[i - 2] == "_"))
            j = i + 1
            while j < n:
                if escapes and s[j] == "\\":
                    j += 2
                    continue
                if s[j] == "'":
                    if j + 1 < n and s[j + 1] == "'":
                        j += 2
                        continue
                    break
                j += 1
            out.append("''" + "\n" * s.count("\n", i, j + 1))
            i = j + 1
            continue
        if c == "$" and not (i > 0 and (s[i - 1].isalnum() or s[i - 1] == "_")):
            m = re.match(r"\$(?:[A-Za-z_][A-Za-z0-9_]*)?\$", s[i:])
            if m:
                out.append(" ")
                i += len(m.group(0))
                continue
        out.append(c)
        i += 1
    return "".join(out)

DECL = re.compile(r'\bCREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE|AGGREGATE)\s+'
                  r'((?:"?\w+"?\s*\.\s*)?"?\w+"?)\s*\(', re.I)

def definitions(path):
    """(name, argument types text, line) for each definition in the file."""
    text = code(open(path, encoding="utf-8").read())
    for m in DECL.finditer(text):
        name = re.sub(r'[\s"]', "", m.group(1)).lower().split(".")[-1]
        i = j = m.end()
        depth = 1
        while j < len(text) and depth:
            depth += (text[j] == "(") - (text[j] == ")")
            j += 1
        args = re.sub(r"(?:\bdefault\b|=)[^,]*", "", text[i:j - 1].lower())
        yield name, re.sub(r"\s+", " ", args).strip(), text.count("\n", 0, m.start()) + 1

places = collections.defaultdict(set)
first_line = {}
twice = []
for path in sorted(glob.glob("sql/extension/[0-9]*.sql")):
    for name, _, line in definitions(path):
        places[name].add(EXT)
        first_line.setdefault((name, EXT), f"{path}:{line}")
for path in sorted(glob.glob("sql/modules/**/*.sql", recursive=True)):
    seen = {}
    for name, args, line in definitions(path):
        places[name].add(path)
        first_line.setdefault((name, path), f"{path}:{line}")
        if (name, args) in seen:
            twice.append(f"{name}({args}) at {path}:{seen[(name, args)]} and :{line}")
        seen[(name, args)] = line

found = {name: " ".join(sorted(ps)) for name, ps in places.items() if len(ps) > 1}

problems = []
for name in sorted(found):
    where = ", ".join(first_line[(name, p)] for p in sorted(places[name]))
    problems.append(f"{name} is defined in more than one place: {where}")
problems += [f"defined twice in one file: {t}" for t in twice]

if problems:
    print("check-module-shadowing: a function is defined in more than one place.")
    print("  sql/modules/ loads after CREATE EXTENSION, so a module's definition replaces")
    print("  the extension's and an edit to the extension's copy is dead code.")
    for p in problems:
        print("  " + p)
    print("Fix: keep the one definition (an overload goes beside the name's other")
    print("definitions) and delete the rest.")
    sys.exit(1)

# ---------------------------------------------------------------------------
# Tables both trees define: their indexes and triggers.
#
# A module's CREATE TABLE IF NOT EXISTS of an extension table does nothing,
# but an index it adds to that table is real, so a fresh CREATE EXTENSION
# and a module-loaded install would be different databases.  Indexes on
# the tables both trees define are compared by NAME SET: a name present in
# one tree and absent from the other is the failure this catches; two
# definitions of the same index that differ in their columns are a
# separate (unhandled) case.  A name present in one tree and absent
# from the other is the failure this catches; two definitions of the same
# index that differ in their columns are a separate (unhandled) case.
OBJ_RE = {
    'index':   re.compile(r'CREATE\s+INDEX\s+(?:IF\s+NOT\s+EXISTS\s+)?([A-Za-z0-9_."]+)', re.I),
    'table':   re.compile(r'CREATE\s+TABLE\s+(?:IF\s+NOT\s+EXISTS\s+)?([A-Za-z0-9_."]+)', re.I),
    'trigger': re.compile(r'CREATE\s+(?:OR\s+REPLACE\s+)?TRIGGER\s+([A-Za-z0-9_."]+)', re.I),
    'view':    re.compile(r'CREATE\s+(?:OR\s+REPLACE\s+)?VIEW\s+([A-Za-z0-9_."]+)', re.I),
}

# An index is only DRIFT if both trees define the table it sits on.  Most
# one-sided indexes here are not drift at all: sql/modules/utilities/ and
# sql/modules/advanced/ define tables the extension tree never mentions (CDC
# logs, audit logs, temporal snapshots), and sql/extension/ defines
# pdb_node_graphs and pdb_edge_scope which the module tree never mentions.
# Their indexes are one-sided because their TABLES are, which is correct.
#
# Scoping to shared tables turns 58 uninteresting asymmetries into the few
# that matter -- an index missing from one copy of a table BOTH trees claim
# to define.  That is the shape of the drift the body comparison misses.
ALLOWED_ONE_SIDED = set()

# Comments and strings, read left to right as one token stream: a -- inside
# a literal ('--tls-cert') is not a comment, and an apostrophe inside a
# comment opens no string.  Stripping comments first and blanking strings
# after left one stray quote per such literal, and an odd count swallowed
# the next CREATE INDEX into a "string".
SQL_TOKEN = re.compile(r"'(?:[^']|'')*'|--[^\n]*")

def strip_comments(s, blank_strings=False):
    def sub(m):
        t = m.group(0)
        if t.startswith("'"):
            return "''" if blank_strings else t
        return ''
    return SQL_TOKEN.sub(sub, s)

def objects(paths, kind):
    out = {}
    for p in paths:
        s = open(p, encoding='utf-8', errors='replace').read()
        s = strip_comments(s)
        for m in OBJ_RE[kind].finditer(s):
            out.setdefault(m.group(1).lower().strip('"'), p)
    return out

ext_files = sorted(glob.glob('sql/extension/[0-9]*.sql'))
mod_files = sorted(glob.glob('sql/modules/**/*.sql', recursive=True))

# Tables are deliberately asymmetric -- a module RELOAD must not recreate
# them -- so table NAMES are used only to scope the index and trigger
# comparisons below, never compared directly.
#
# TRIGGERS ARE COMPARED BY A DIFFERENT RULE THAN INDEXES, and the audit that
# established that (2026-08-21) is worth stating.
#
# For indexes, one-sided on a shared table IS drift: both trees claim to
# define the table, so both should define its indexes.  For triggers it is
# NOT.  Measured against two live installs:
#
#     extension only (CREATE EXTENSION):        21 triggers on pdb_nodes/pdb_edges
#     extension + modules (the dev/test path):  27
#
# The module tree ADDS triggers -- hooks, CDC, revision history, vector
# dimension checks -- on top of every extension trigger, rather than
# shadowing any.  All 21 extension triggers are present in both installs.
# Applying the index rule here would report 34 asymmetries, every one of
# them correct behaviour.
#
# What WOULD be drift is a trigger defined in BOTH trees with DIFFERENT
# bodies: a module reload would then silently re-arm it with different
# semantics.  There are 4 such triggers and all 4 are byte-identical today.
# That is what is compared.
ext_tables = set(objects(ext_files, 'table'))
mod_tables = set(objects(mod_files, 'table'))
shared_tables = ext_tables & mod_tables

def indexes_on_shared(paths):
    """index name -> (file, table), for indexes on tables BOTH trees define."""
    on = re.compile(r'CREATE\s+INDEX\s+(?:IF\s+NOT\s+EXISTS\s+)?([A-Za-z0-9_."]+)'
                    r'\s+ON\s+(?:ONLY\s+)?([A-Za-z0-9_."]+)', re.I)
    out = {}
    for p in paths:
        s = open(p, encoding='utf-8', errors='replace').read()
        # Blank single-quoted strings before matching.  Several modules
        # EMBED index DDL in advisory text ("'suggestion', 'CREATE INDEX
        # idx_nodes_props_gin ON pdb_nodes USING gin (properties)'"), and
        # a naive match reports those as one-sided objects that no install
        # path ever creates.  Two of the first three findings from this
        # check were exactly that.
        s = strip_comments(s, blank_strings=True)
        for m in on.finditer(s):
            idx = m.group(1).lower().strip('"')
            tbl = m.group(2).lower().strip('"').split('.')[-1]
            if tbl in shared_tables:
                out.setdefault(idx, (p, tbl))
    return out

one_sided = []
e, m = indexes_on_shared(ext_files), indexes_on_shared(mod_files)
for n in sorted(set(e) - set(m)):
    if n not in ALLOWED_ONE_SIDED:
        one_sided.append(('index', n, 'extension only', f"{e[n][0]} on {e[n][1]}"))
for n in sorted(set(m) - set(e)):
    if n not in ALLOWED_ONE_SIDED:
        one_sided.append(('index', n, 'module only', f"{m[n][0]} on {m[n][1]}"))

if one_sided:
    print("FAIL: objects defined in one SQL tree but not the other.")
    print("      A fresh CREATE EXTENSION and a module-loaded install would")
    print("      then be different databases.")
    print()
    for kind, n, side, where in one_sided:
        print(f"  {kind} {n} — {side} ({where})")
    print()
    print("Fix: define it in both, or add it to ALLOWED_ONE_SIDED in")
    print("scripts/check-module-shadowing.sh with a reason.")
    sys.exit(1)

# --- triggers: compare BODIES where both trees define the same name --------
TRG_DEF = re.compile(r'CREATE\s+(?:OR\s+REPLACE\s+)?TRIGGER\s+([A-Za-z0-9_."]+)'
                     r'((?:.|\n)*?);', re.I)

def trigger_defs(paths):
    """trigger name -> (file, normalized body), for every CREATE TRIGGER."""
    out = {}
    for p in paths:
        s = open(p, encoding='utf-8', errors='replace').read()
        s = strip_comments(s, blank_strings=True)
        for m in TRG_DEF.finditer(s):
            name = m.group(1).lower().strip('"')
            body = re.sub(r'\s+', ' ', m.group(2)).strip().lower()
            out.setdefault(name, (p, body))
    return out

et, mt = trigger_defs(ext_files), trigger_defs(mod_files)
shared_triggers = sorted(set(et) & set(mt))
trigger_drift = []
for n in shared_triggers:
    if et[n][1] != mt[n][1]:
        trigger_drift.append((n, et[n][0], mt[n][0]))

if trigger_drift:
    print("FAIL: triggers defined in BOTH SQL trees with different bodies.")
    print("      A module reload would re-arm them with different semantics")
    print("      than CREATE EXTENSION installed.")
    print()
    for n, ef, mf in trigger_drift:
        print(f"  trigger {n}")
        print(f"    extension: {ef}")
        print(f"    module:    {mf}")
    print()
    print("Fix: make the two definitions identical, or define it in only one")
    print("tree.  One-sided triggers are FINE -- the module tree adds hooks,")
    print("CDC, and history triggers on top of the extension's.  Two")
    print("DIFFERENT definitions of one name is the failure.")
    sys.exit(1)

print(f"check-module-shadowing: OK: {len(places)} function names, each defined in one "
      f"place; {len(set(e) | set(m))} indexes on "
      f"{len(shared_tables)} shared tables symmetric; "
      f"{len(shared_triggers)} shared triggers identical.")
PY
