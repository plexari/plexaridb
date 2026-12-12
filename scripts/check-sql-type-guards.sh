#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-sql-type-guards.sh — generated SQL compares a property's value
# within its JSON type, and grouping keys carry the value's identity.
#
# THE CLASS
#
# `properties->>'k'` is a property's TEXT: the number 9 and the string
# '9' both read '9', and a cast of it ('abc'::bigint) raises.  In Cypher
# '9' = 9 is false, and the string and the number are different keys.
# A renderer that compares the text matches the number 9 to WHERE
# n.k = '9' (in the scan probe, inline properties, or the aggregate
# pushdown's filter), and a key built from display text or cut at a fixed
# length merges "9" with 9 in a GROUP BY and in count(DISTINCT), and
# merges two long keys that share a prefix.
#
# WHAT IT FLAGS
#
#  1. In a string literal of src/query/**/*.c, a `->>` extraction that is
#     compared (=, <>, !=, [NOT] IN, [NOT] LIKE, ~, ordered) or cast and compared,
#     when the statement writing it has no `jsonb_typeof` guard and no
#     type-exact containment (`@>`), unless its function is listed below
#     with the reason.
#  2. In src/query/cypher/cypher_exec_agg.c, where the grouping and
#     DISTINCT keys are built: cypher_jsonb_to_cstring (display text) and
#     a fixed-size key buffer (AGG_KEY_MAXLEN, `char kb[`).
#  3. In the row-set comparators of src/query/cypher/cypher_exec.c (the
#     DISTINCT / UNION hash and equality): display text or a jsonb
#     comparison where the canonical key belongs -- a hash and an
#     equality that disagree split 9 from 9.0 in RETURN DISTINCT while
#     grouping merges them.
#  4. In sql/extension/*.sql, a tenant tag read as text and compared
#     (`->>'tenant_id' =`): a tenant id is a string by contract, compared
#     as JSON (`->'tenant_id' = to_jsonb(<tenant>)`), so the number 5 is
#     no tenant '5' -- on the select policies, the write rules and the
#     role backstop alike.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

# file:function -> why its text comparison is exact
LISTED = {
    "cypher_exec_helpers.c:append_composite_where_sql":
        "the ->> conjuncts run beside the type-exact @> containment the "
        "same function emits; its label-filter mode takes typed to_jsonb "
        "arms instead",
}
LIT = re.compile(r'"((?:[^"\\]|\\.)*)"')
CMP = re.compile(r"->>\s*(?:%s|'[^']*'|\w+)\s*\)?\s*"
                 r"(?:::\s*\w+\s*)?(?:COLLATE\s+\\?\"\w+\\?\"\s*)?"
                 r"(=|<>|!=|<|>|(?:NOT\s+)?IN\b|(?:NOT\s+)?LIKE\b|~|%s)")
FUNC = re.compile(r"^([a-z_][a-z0-9_]*)\(")
bad = []
for path in sorted(glob.glob("src/query/**/*.c", recursive=True)):
    lines = open(path, encoding="utf-8", errors="replace").read().split("\n")
    base = path.rsplit("/", 1)[-1]
    fn = "?"
    for i, line in enumerate(lines):
        m = FUNC.match(line)
        if m:
            fn = m.group(1)
        code = line.split("//", 1)[0]
        if "->>" not in code:
            continue
        if not any(CMP.search(lit) for lit in LIT.findall(code)):
            continue
        if f"{base}:{fn}" in LISTED:
            continue
        # the statement: back to the line opening the call, on to its ';'
        j = i
        while j > 0 and ";" not in lines[j - 1] and "{" not in lines[j - 1] \
                and "}" not in lines[j - 1]:
            j -= 1
        k = i
        while k < len(lines) - 1 and ";" not in lines[k]:
            k += 1
        stmt = "\n".join(lines[j:k + 1])
        if "jsonb_typeof" in stmt or "@>" in stmt:
            continue
        bad.append(f"{path}:{i + 1}: {fn}(): a ->> value compared without "
                   f"its JSON type: {code.strip()[:90]}")

AGG = "src/query/cypher/cypher_exec_agg.c"
for i, line in enumerate(open(AGG, encoding="utf-8", errors="replace"), 1):
    code = line.split("//", 1)[0]
    if "cypher_jsonb_to_cstring" in code:
        bad.append(f"{AGG}:{i}: display text where keys are built "
                   f"(agg_group_key_append is the canonical key)")
    if re.search(r"\bAGG_KEY_MAXLEN\b|char\s+kb\s*\[", code):
        bad.append(f"{AGG}:{i}: a fixed-size key buffer (agg_key_table_create "
                   f"keys on the whole key)")
EXEC = "src/query/cypher/cypher_exec.c"
ROWSET = {"row_hash_value", "rows_equal_cols", "rows_equal_slots",
          "row_values_canon_equal", "row_values_entity_cmp"}
fn = "?"
for i, line in enumerate(open(EXEC, encoding="utf-8", errors="replace"), 1):
    m = FUNC.match(line)
    if m:
        fn = m.group(1)
    if fn not in ROWSET:
        continue
    code = line.split("//", 1)[0]
    if "cypher_jsonb_to_cstring" in code or "compareJsonbContainers" in code:
        bad.append(f"{EXEC}:{i}: {fn}(): a row-set comparator off the "
                   f"canonical key (cypher_value_canonical_key)")
for path in sorted(glob.glob("sql/extension/*.sql")):
    for i, line in enumerate(open(path, encoding="utf-8", errors="replace"), 1):
        code = line.split("--", 1)[0]
        if re.search(r"->>\s*'tenant_id'\s*(=|<>|!=|IN\b)", code):
            bad.append(f"{path}:{i}: a tenant tag compared as text (compare "
                       f"->'tenant_id' with to_jsonb of the tenant)")
if bad:
    print("check-sql-type-guards: a value compared or keyed without its type:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-sql-type-guards: OK -- generated comparisons keep the JSON type; "
      "keys are canonical and whole")
PY
