#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-inline-container-eq.sh -- a list or a map value compares by
# equality wherever a statement gives it: an inline map's value, a WHERE
# parameter, an outer value a subquery's WHERE reads.
#
# THE CLASS
#
# Containment (`@>`, jsonb_contains) reads a list as a set and a map as a
# subset, so it is not equality.  A literal list in an inline map is
# peeled onto the WHERE and compared exactly, but the same value given as
# a parameter or a variable reaches the renderers, where:
# - containment, as the scan, an expand's destination, the shortest-path
#   targets and the count tiers would emit it (`properties @> map`), lets
#   {k: $k} with $k = [3, 1] match k = [1, 2, 3], and {m: {a: 1}} match
#   {a: 1, b: 2};
# - a per-key emitter (an expand's relationship, the multi-hop, closure
#   and var-length SQL, the comprehension) that emits nothing for a list
#   or a map lets the key match every row;
# - the var-length end check and the one-hop EXISTS / COUNT SQL have the
#   same containment hazard, the latter even for a literal.
# A null the statement supplies ({k: null}, {k: $v} with $v null) must
# match nothing: a per-key renderer that adds nothing for it matches every
# row, and containment matches a node storing a JSON null, where Cypher's
# `n.k = null` is null.  A WHERE parameter holding a list or a map read as
# its first element would test n.k = $k with $k = [3, 1] against 3, missing
# the node holding [3, 1] and matching one holding 3.  A subquery's WHERE
# that compares an outer list or map as its JSON text takes [1] and [1.0]
# for different values.
#
# THE RULE
#
# 1. resolve_param_value (cypher_exec_helpers.c) refuses a value whose root
#    is not a scalar (JB_ROOT_IS_SCALAR) before it reads an element.
# 2. Every SQL emission of an evaluated map as one containment
#    (`properties @> %s::jsonb`) under src/query is followed, in the same
#    brace block, by append_inline_container_eq_sql -- or the block tests
#    each list or map value itself (`properties->%s = %s::jsonb`, MERGE),
#    or it is append_inline_props_containment, which builds its map from
#    scalars only (and that filter is checked).
# 3. emit_inline_props_sql gives a list or map value (jbvBinary) its
#    equality through append_container_key_eq_sql, and
#    append_inline_props_sql, which evaluates the map without a row,
#    refuses a null the statement supplied (inline_map_supplies_null:
#    an entry written null or a parameter) before it emits.  The
#    containment follow-up (append_inline_container_eq_sql) and the C test
#    (inline_containers_equal) match a null value to nothing.
# 4. Every jsonb_contains call under src/query is followed, in the same
#    function, by inline_containers_equal.
# 5. The one-hop subquery's WHERE reads an outer value (a variable, a
#    property of one, a parameter) as a scalar only: subq_scalar_of_jsonb
#    declines a list or a map (JB_ROOT_IS_SCALAR -> return false) before it
#    reads one, every outer operand goes through it, and the residual
#    evaluator compares what it declines.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re
import subprocess
import sys

bad = []


def strip(s):
    s = re.sub(r"/\*.*?\*/", lambda m: re.sub(r"[^\n]", " ", m.group(0)), s, flags=re.S)
    s = re.sub(r"//[^\n]*", "", s)
    return s


def functions(t):
    out = []
    for m in re.finditer(r"^([A-Za-z_]\w*)\s*\([^;{]*\)\s*\{", t, re.M):
        i, depth = m.end(), 1
        while i < len(t) and depth:
            depth += {"{": 1, "}": -1}.get(t[i], 0)
            i += 1
        out.append((m.group(1), m.start(), i))
    return out


def owner(funcs, pos):
    for n, s, e in funcs:
        if s <= pos < e:
            return n, s, e
    return None, 0, 0


def block_end(t, pos):
    """The end of the innermost brace block holding pos."""
    depth, i = 0, pos
    while i > 0:
        i -= 1
        if t[i] == "}":
            depth += 1
        elif t[i] == "{":
            if depth == 0:
                break
            depth -= 1
    j, depth = i + 1, 1
    while j < len(t) and depth:
        depth += {"{": 1, "}": -1}.get(t[j], 0)
        j += 1
    return j


def body(t, funcs, name):
    return next((t[s:e] for n, s, e in funcs if n == name), None)


line = lambda t, pos: t.count("\n", 0, pos) + 1

files = [f for f in subprocess.run(["git", "ls-files", "src/query"], capture_output=True,
                                   text=True, check=True).stdout.split()
         if f.endswith(".c")]
text = {f: strip(open(f).read()) for f in files}
funcs = {f: functions(text[f]) for f in files}

H = "src/query/cypher/cypher_exec_helpers.c"
X = "src/query/cypher/cypher_expr.c"
for f in (H, X):
    if f not in text:
        bad.append(f"{f}: not found")
if bad:
    print("\n".join(bad))
    sys.exit(1)

# 1. resolve_param_value refuses a container before reading an element
rp = body(text[H], funcs[H], "resolve_param_value")
if rp is None:
    bad.append(f"{H}: resolve_param_value not found")
else:
    s = rp.find("JB_ROOT_IS_SCALAR")
    it = rp.find("JsonbIteratorInit")
    if s < 0 or it < 0 or s > it:
        bad.append(f"{H}: resolve_param_value reads a parameter's first element without "
                   "first refusing a list or a map (JB_ROOT_IS_SCALAR)")

# 2. every whole-map containment is followed by the containers' equality
SCALAR_ONLY = "append_inline_props_containment"
sites = 0
for f in files:
    t = text[f]
    for m in re.finditer(r"properties\s*@>\s*%s::jsonb", t):
        sites += 1
        name, fs, fe = owner(funcs[f], m.start())
        rest = t[m.end():block_end(t, m.start())]
        if name == SCALAR_ONLY:
            continue
        if "append_inline_container_eq_sql(" in rest:
            continue
        if re.search(r"properties->%s\s*=\s*%s::jsonb", rest):
            continue
        bad.append(f"{f}:{line(t, m.start())} ({name}): emits a map as one containment "
                   "without append_inline_container_eq_sql after it: a list or map value "
                   "would match as a set or a subset")
sc = body(text[H], funcs[H], SCALAR_ONLY)
if sc is None or not re.search(r"val\.type\s*!=\s*jbvString\s*&&\s*val\.type\s*!=\s*jbvNumeric"
                               r"\s*&&\s*val\.type\s*!=\s*jbvBool\s*\)\s*continue", sc):
    bad.append(f"{H}: {SCALAR_ONLY} no longer keeps only scalar values in its containment")
if sites < 4:
    bad.append(f"expected the scan, the id-resolved scan, the subquery and MERGE to emit a "
               f"map containment ({sites} found)")

# 3. the per-key emitter tests a list or a map by equality
em = body(text[H], funcs[H], "emit_inline_props_sql")
if em is None or not re.search(r"jbvBinary\s*\)\s*\{[^}]*append_container_key_eq_sql\s*\(",
                               em, re.S):
    bad.append(f"{H}: emit_inline_props_sql adds no equality for a list or map value")
ck = body(text[H], funcs[H], "append_container_key_eq_sql") or ""
if "jsonb_value_holds_null" not in ck or not re.search(r"properties->%s\s*=\s*%s::jsonb", ck):
    bad.append(f"{H}: append_container_key_eq_sql does not emit jsonb equality, or lets a "
               "value holding a null match")
ce = body(text[H], funcs[H], "append_inline_container_eq_sql") or ""
if "append_container_key_eq_sql(" not in ce:
    bad.append(f"{H}: append_inline_container_eq_sql does not test each list or map value")
if not re.search(r"jbvBinary\s*\|\|\s*v\.type\s*==\s*jbvNull", ce):
    bad.append(f"{H}: append_inline_container_eq_sql lets a null value match (a node "
               "storing a JSON null)")
ap = body(text[H], funcs[H], "append_inline_props_sql") or ""
sn = ap.find("inline_map_supplies_null(")
em_at = ap.find("emit_inline_props_sql(")
if sn < 0 or em_at < 0 or sn > em_at or "AND false" not in ap[sn:em_at]:
    bad.append(f"{H}: append_inline_props_sql emits a map without first refusing a null "
               "the statement supplied (inline_map_supplies_null -> AND false)")
sup = body(text[H], funcs[H], "inline_map_supplies_null") or ""
if not re.search(r"inline_props->tag\s*==\s*CYP_AST_PARAM", sup) or \
        not re.search(r"tag\s*!=\s*CYP_AST_LITERAL_NULL\s*&&\s*e->value->tag\s*!=\s*"
                      r"CYP_AST_PARAM", sup) or "jbvNull" not in sup:
    bad.append(f"{H}: inline_map_supplies_null no longer reads a written null, a "
               "parameter's null and a whole-map parameter's nulls from the map's AST")

# 4. every C containment test is followed by the containers' equality
calls = 0
for f in files:
    t = text[f]
    for m in re.finditer(r"\bjsonb_contains\b", t):
        calls += 1
        name, fs, fe = owner(funcs[f], m.start())
        if "inline_containers_equal(" not in t[m.end():fe]:
            bad.append(f"{f}:{line(t, m.start())} ({name}): jsonb_contains without "
                       "inline_containers_equal after it")
ice = body(text[H], funcs[H], "inline_containers_equal") or ""
if not re.search(r"v\.type\s*==\s*jbvNull\s*\)\s*return\s+false", ice):
    bad.append(f"{H}: inline_containers_equal lets a null value match")
if "compareJsonbContainers" not in ice or "jsonb_value_holds_null" not in ice:
    bad.append(f"{H}: inline_containers_equal does not compare each list or map value "
               "by equality, or lets a value holding a null match")

# 5. the subquery WHERE declines an outer list or map
sj = body(text[X], funcs[X], "subq_scalar_of_jsonb")
if sj is None:
    bad.append(f"{X}: subq_scalar_of_jsonb (the subquery WHERE's outer-value reader) not found")
else:
    g = re.search(r"!\s*JB_ROOT_IS_SCALAR\s*\(\s*jb\s*\)\s*\)\s*return\s+false\s*;", sj)
    rd = sj.find("JsonbExtractScalar")
    if not g or rd < 0 or g.start() > rd:
        bad.append(f"{X}: subq_scalar_of_jsonb reads an outer value without first declining "
                   "a list or a map (JB_ROOT_IS_SCALAR -> return false)")
os_ = body(text[X], funcs[X], "subq_operand_scalar") or ""
if os_.count("subq_scalar_of_jsonb(") < 2 or "cypher_jsonb_to_cstring" in os_:
    bad.append(f"{X}: subq_operand_scalar reads an outer variable or property other than "
               "through subq_scalar_of_jsonb")

if bad:
    print("check-inline-container-eq: a list or map value compares other than by equality:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-inline-container-eq: OK ({sites} map containments, {calls} C containment "
      "tests, each followed by the containers' equality)")
PY
