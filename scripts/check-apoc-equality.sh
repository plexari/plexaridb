#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-apoc-equality.sh -- the APOC collection functions compare elements
# as Cypher does, on both surfaces.
#
# THE CLASS
#
# Cypher compares values by value: 1 and 1.0, [1] and [1.0], {a: 1} and
# {a: 1.0} are equal.  An APOC collection function that compares elements
# by their serialized text (jsonb_out and strcmp in C, or a ::text
# rendering grouped or compared in SQL) keeps them apart, and then the
# Cypher form (the C code in the evaluator) and the SQL form of one
# function disagree, or both disagree with Cypher.  A set of seen values
# with a fixed capacity, as a C toSet could keep, stops deduplicating once
# it is full.
#
# THE RULE
#
#  1. Every apoc_coll_* and apoc_map_* SQL function (sql/extension,
#     sql/modules) is classified below: EQUALITY when it tests elements
#     for equality, OTHER with the reason it does not.  A new function
#     fails until it is classified.
#  2. No copy of an EQUALITY function compares, groups or counts a ::text
#     or #>> rendering of a value: jsonb equality (numbers by value at any
#     depth) is the comparison.  Ordering by text is not equality.
#  3. The C implementations the Cypher evaluator holds (src/query/cypher/
#     cypher_func.c: coll.distinct / toSet, indexOf, contains, union,
#     intersection, subtract) compare canonical keys (coll_elem_key) and
#     never serialize with jsonb_out; the key set has no fixed capacity.
#  4. Every EQUALITY function has a case in test/sql/plexaridb_apoc.sql's
#     "The collection functions compare elements as Cypher does" section,
#     which runs it on both surfaces and against a Cypher oracle.
# Pass a repository root to check another tree (the teeth do).
set -u
root="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

python3 - "$root" <<'PY'
import glob, os, re, sys

root = sys.argv[1]
bad = []

EQUALITY = {
    "contains", "containsall", "containsallsorted", "containsduplicates",
    "containssorted", "different", "disjunction", "dropduplicateneighbors",
    "duplicates", "duplicateswithcount", "frequencies", "frequenciesasmap",
    "indexof", "intersection", "isequalcollection", "occurrences",
    "removeall", "split", "subtract", "toset", "union",
    "map_clean",
}
OTHER = {
    "avg": "arithmetic", "combinations": "positions", "elements": "positions",
    "fill": "builds a list", "flatten": "structure", "insertall": "positions",
    "max": "ordering", "min": "ordering", "pairs": "positions",
    "pairsmin": "positions", "pairwithoffset": "positions",
    "partition": "positions", "randomitem": "random", "randomitems": "random",
    "reverse": "positions", "runningtotal": "arithmetic", "set": "positions",
    "shuffle": "random", "sort": "ordering", "sortmaps": "ordering",
    "sortmulti": "ordering", "sorttext": "ordering", "stdev": "arithmetic",
    "sum": "arithmetic", "sumlongs": "arithmetic",
    "unionall": "concatenates, compares nothing", "zip": "positions",
    "ziptorows": "positions",
    "map_flatten": "keys", "map_fromlists": "keys", "map_fromnodes": "reads nodes",
    "map_frompairs": "keys", "map_fromvalues": "keys", "map_get": "keys",
    "map_groupby": "keys by the value's text, as APOC's toString does",
    "map_groupbymulti": "keys by the value's text, as APOC's toString does",
    "map_keys": "keys", "map_merge": "keys", "map_mergelist": "keys",
    "map_mget": "keys", "map_removekey": "keys", "map_removekeys": "keys",
    "map_setentry": "keys", "map_setkey": "keys", "map_setlists": "keys",
    "map_setpairs": "keys", "map_setvalues": "keys",
    "map_sortedproperties": "keys", "map_submap": "keys",
    "map_unflatten": "keys", "map_updatetree": "keys", "map_values": "keys",
}


def read(rel):
    with open(os.path.join(root, rel), encoding="utf-8", errors="replace") as f:
        return f.read()


def short(name):
    return name[len("apoc_coll_"):] if name.startswith("apoc_coll_") else name[len("apoc_"):]


sql_files = sorted(
    os.path.relpath(p, root)
    for p in glob.glob(os.path.join(root, "sql/extension/*.sql"))
    + glob.glob(os.path.join(root, "sql/modules/**/*.sql"), recursive=True))
defs = []   # (file, name, body)
for rel in sql_files:
    t = read(rel)
    for m in re.finditer(r"CREATE OR REPLACE FUNCTION (?:plexaridb\.)?(apoc_(?:coll|map)_\w+)\s*\(", t):
        a = t.find("AS $$", m.end())
        b = t.find("$$ LANGUAGE", a + 5)
        if a < 0 or b < 0:
            # A C function (AS 'MODULE_PATHNAME', ...) has no SQL body.
            body = ""
        else:
            body = t[a + 5:b]
        nxt = t.find("CREATE OR REPLACE FUNCTION", m.end())
        if nxt >= 0 and a > nxt:
            body = ""
        defs.append((rel, m.group(1), body))

names = {short(n) for _, n, _ in defs}
if len(names) < 60:
    bad.append(f"found {len(names)} apoc_coll_/apoc_map_ functions; expected at least 60 "
               "(a moved file? update this check)")
for n in sorted(names - EQUALITY - set(OTHER)):
    bad.append(f"apoc_{'coll_' + n if not n.startswith('map_') else n}: not classified -- add it "
               "to EQUALITY (and a case in the test) or to OTHER with its reason")
for n in sorted((EQUALITY | set(OTHER)) - names):
    bad.append(f"{n}: classified here but defined nowhere (renamed? update this check)")

TEXT_CMP = [
    (r"(?:::\s*text|#>>\s*'\{\}')\s*(?:=|<>|!=|\bIN\b|\bNOT\s+IN\b)", "compares a text rendering"),
    (r"(?:=|<>|!=)\s*[\w.]+\s*(?:::\s*text|#>>\s*'\{\}')", "compares a text rendering"),
    (r"\bGROUP\s+BY\b(?:(?!\bORDER\s+BY\b|\bHAVING\b)[^;\n])*::\s*text", "groups by a text rendering"),
    (r"\bDISTINCT\b[^;()]*\([^;()]*::\s*text|\bDISTINCT\s+[\w.]+\s*::\s*text", "counts a text rendering"),
]
for rel, name, body in defs:
    if short(name) not in EQUALITY or not body:
        continue
    code = re.sub(r"--[^\n]*", " ", body)
    for rx, what in TEXT_CMP:
        if re.search(rx, code, re.I | re.S):
            bad.append(f"{rel}: {name} {what}; compare jsonb values (1 = 1.0 at any depth)")

CF = "src/query/cypher/cypher_func.c"
cf = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), read(CF), flags=re.S)


def body_of(t, name):
    m = re.search(r"^" + re.escape(name) + r"\s*\([^;{]*\)\s*\{", t, re.M)
    if m is None:
        return None
    i, d = m.end() - 1, 0
    for j in range(i, len(t)):
        if t[j] == "{":
            d += 1
        elif t[j] == "}":
            d -= 1
            if d == 0:
                return t[i:j + 1]
    return None


def branch(t, fname):
    """The block of the dispatch branch that tests strcmp(lower, fname)."""
    m = re.search(r'if\s*\(\s*strcmp\s*\(\s*lower\s*,\s*"' + re.escape(fname) + r'"\s*\)\s*==\s*0[^{;]*\)\s*\{', t)
    if m is None:
        return None
    i, d = m.end() - 1, 0
    for j in range(i, len(t)):
        if t[j] == "{":
            d += 1
        elif t[j] == "}":
            d -= 1
            if d == 0:
                return t[i:j + 1]
    return None


c_bodies = {
    "func_coll_distinct": body_of(cf, "func_coll_distinct"),
    "func_coll_indexof": body_of(cf, "func_coll_indexof"),
    "apoc.coll.contains": branch(cf, "apoc.coll.contains"),
    "apoc.coll.union": branch(cf, "apoc.coll.union"),
}
for what, b in c_bodies.items():
    if b is None:
        bad.append(f"{CF}: {what} not found (renamed? update this check)")
        continue
    if "coll_elem_key" not in b:
        bad.append(f"{CF}: {what} must compare canonical keys (coll_elem_key)")
    if re.search(r"\bjsonb_out\b|\bJsonbToCString\b", b):
        bad.append(f"{CF}: {what} serializes values to compare them")
    if re.search(r"\[\s*\d+\s*\]\s*;|seen_count\s*<\s*\d+", b):
        bad.append(f"{CF}: {what} keeps values in a fixed-size array")
for alias, target in (("apoc.coll.toset", "func_coll_distinct"), ("apoc.coll.indexof", "func_coll_indexof")):
    if not re.search(r'"' + re.escape(alias) + r'"\s*\)\s*==\s*0[^;{]*\)\s*\{?\s*return\s+' + target + r'\s*\(',
                     cf):
        bad.append(f"{CF}: {alias} must answer through {target}")

TEST = "test/sql/plexaridb_apoc.sql"
tt = read(TEST)
start = tt.find("-- The collection functions compare elements as Cypher does")
end = tt.find("DROP TABLE coll_eq;", start)
section = tt[start:end] if start >= 0 and end > start else ""
if not section:
    bad.append(f"{TEST}: no section \"The collection functions compare elements as Cypher does\"")
else:
    if "same_on_both_surfaces" not in section or "pg_temp.coll_eq_sql" not in section:
        bad.append(f"{TEST}: the section must run each case on both surfaces")
    cased = {m.group(1).lower() for m in re.finditer(r"\('apoc\.((?:coll|map)\.\w+)'", section)}
    for n in sorted(EQUALITY):
        want = "map." + n[4:] if n.startswith("map_") else "coll." + n
        if want not in cased:
            bad.append(f"{TEST}: apoc.{want} has no case in the equality section")

if bad:
    print("check-apoc-equality: an APOC collection function compares other than Cypher's equality:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-apoc-equality: OK ({len(EQUALITY)} equality-testing functions, "
      f"{len(names)} classified)")
PY
