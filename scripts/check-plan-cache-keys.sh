#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# check-plan-cache-keys.sh -- every plan cache in src/query compares its
# full key on a hit.
#
# THE CLASS
#
# A cache that keeps a plan across statements finds an entry by a key.  A
# key that is a hash of what the plan was built from (the SQL text, the
# names it inlines, the session's scope) is not that thing: two inputs
# can hash alike, and a hit that compares only the hash runs the first
# input's plan for the second.  For a 32-bit hash that takes a birthday
# search of about 2^16 inputs; an XOR of name hashes collides with no
# search at all (it cancels a repeated name, so the relationship type
# sets A|A and B|B agree).  Where the plan inlines the session's tenant,
# role or access-control predicates, the second statement runs under the
# first one's scope.
#
# THE RULE
#
# A plan cache is a struct, in a C file under src/query, that
# holds an SPIPlanPtr or a CypherPlanNode pointer.  Its hashed key fields
# are its integer fields named for a hash (`hash`, `_fp`, `fingerprint`)
# -- of the entry itself, or of the struct an HTAB keys it by.
#
#   1. Each hashed field is listed in PAIRED with the text field of the
#      entry that holds what it hashes, or in EXEMPT with the reason a
#      false hit cannot change an answer.  A new hashed field fails until
#      it is classified.
#   2. Every function that finds an entry -- a hash_search(..., HASH_FIND
#      ...) on the cache's table, or a comparison of a hashed field with
#      `==` -- also compares each paired text field (strcmp or memcmp
#      naming it).
#   3. A comparison with the session scope's hash (`scope_fingerprint` or
#      `scope_fp` against a remembered value) outside a plan cache sits in
#      a function that also compares the scope's text (`scope_key`).
#
# A cache keyed by the whole text through HASH_STRINGS (dynahash compares
# the key bytes) has no hashed field and passes item 1 untouched.
#
# KNOWN LIMITS: the rule sees comparisons by name within one function; a
# comparison made in a helper the lookup calls is not seen (inline it, or
# list the helper's caller).  Whether the text compared is all the plan
# depends on is the tests' (plexaridb_plan_cache, plexaridb_cypher_expand_cache).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import glob, re, sys

# (struct, hashed field) -> the entry's text field holding what it hashes.
PAIRED = {
    ("CypherPlanCacheEntry", "hash"): "query_text",
    ("CypherPlanCacheEntry", "fp_hash"): "fp_text",
    ("CypherPlanCacheEntry", "scope_fp"): "scope_text",
    ("MultihopPlanCacheEntry", "sql_hash"): "sql",
    ("ExpandPlanShapeKey", "edge_types_hash"): "names_key",
    ("ExpandPlanShapeKey", "dst_labels_hash"): "names_key",
    ("ExpandPlanShapeKey", "sort_keys_hash"): "names_key",
    ("ExpandPlanShapeKey", "scope_fp"): "names_key",
}
# (struct, hashed field) -> why a false hit changes no answer.
EXEMPT = {
}

files = sorted(glob.glob("src/query/**/*.c", recursive=True))


def strip(src):
    """Comments and string literals blanked, offsets kept."""
    out, i, n = [], 0, len(src)
    while i < n:
        if src.startswith("/*", i):
            j = src.find("*/", i + 2)
            j = n if j < 0 else j + 2
            out.append(re.sub(r"[^\n]", " ", src[i:j]))
        elif src.startswith("//", i):
            j = src.find("\n", i)
            j = n if j < 0 else j
            out.append(" " * (j - i))
        elif src[i] in "\"'":
            q, j = src[i], i + 1
            while j < n and src[j] != q:
                j += 2 if src[j] == "\\" else 1
            j += 1
            out.append(src[i] + " " * (j - i - 2) + src[i])
        else:
            j = i + 1
            out.append(src[i])
        i = j
    return "".join(out)


def functions(src):
    """name -> body of each top-level function."""
    out, i, head, n = {}, 0, 0, len(src)
    while i < n:
        if src[i] == "{":
            d, j = 0, i
            while j < n:
                d += {"{": 1, "}": -1}.get(src[j], 0)
                j += 1
                if d == 0:
                    break
            m = re.search(r"(\w+)\s*\([^;{}]*\)\s*$", src[head:i])
            if m and not src[head:i].rstrip().endswith("="):
                out[m.group(1)] = src[i:j]
            i = head = j
            continue
        if src[i] in ";}":
            head = i + 1
        i += 1
    return out


struct_re = re.compile(r"typedef\s+struct\s+(\w+)?\s*\{(.*?)\}\s*(\w+)\s*;", re.S)
bad, seen_pairs = [], set()
caches = 0
for path in files:
    src = strip(open(path, errors="replace").read())
    structs = {}
    for m in struct_re.finditer(src):
        fields = []
        for decl in m.group(2).split(";"):
            dm = re.match(r"\s*([\w\s\*]+?)\s*(\**)\s*(\w+)\s*(\[[^\]]*\])?\s*$", decl)
            if dm:
                fields.append((dm.group(1).split()[-1] + dm.group(2), dm.group(3)))
        structs[m.group(3)] = fields
    fns = functions(src)
    for name, fields in structs.items():
        if not any(t in ("SPIPlanPtr", "CypherPlanNode*") for t, _ in fields):
            continue
        caches += 1
        texts = {f for t, f in fields if t.startswith("char")}
        key_structs = [name]
        if fields and fields[0][0] in structs:
            key_structs.append(fields[0][0])      # an HTAB keyed by a struct
        tables = set()
        for fbody in fns.values():
            if re.search(r"entrysize\s*=\s*sizeof\s*\(\s*%s\s*\)" % name, fbody):
                tables |= set(re.findall(r"\b(\w+)\s*=\s*hash_create\s*\(", fbody))
        for ks in key_structs:
            for t, f in structs.get(ks, []):
                if not re.search(r"int|uint", t) or not re.search(r"hash|_fp$|fingerprint", f):
                    continue
                seen_pairs.add((ks, f))
                if (ks, f) in EXEMPT:
                    continue
                if (ks, f) not in PAIRED:
                    bad.append(f"{path}: {ks}.{f} is a hashed key of the plan cache "
                               f"{name}, classified neither in PAIRED (the text a hit "
                               f"compares) nor in EXEMPT")
                    continue
                text = PAIRED[(ks, f)]
                if text not in texts:
                    bad.append(f"{path}: {name} has no text field {text} for "
                               f"{ks}.{f} to be compared by")
                    continue
                cmp_text = re.compile(r"\b(?:strcmp|memcmp)\s*\([^;]*?(?:->|\.)\s*%s\b" % text)
                for fname, fbody in fns.items():
                    finds = any(re.search(r"\bhash_search\s*\(\s*%s\s*,[^;]*HASH_FIND" % re.escape(tb),
                                          fbody) for tb in tables)
                    compares = ks == name and re.search(r"(?:->|\.)\s*%s\s*==" % f, fbody)
                    if (finds or compares) and not cmp_text.search(fbody):
                        bad.append(f"{path}: {fname} finds a {name} by {ks}.{f} without "
                                   f"comparing {text}: two inputs that hash alike would "
                                   f"share one plan")
    # 3. the scope's hash compared outside a plan cache
    for fname, fbody in fns.items():
        if re.search(r"\b\w+\s*==\s*\w+\s*->\s*scope_fingerprint\b|"
                     r"\bscope_fingerprint\s*==|\bscope_fp\s*==\s*scope_fp\b", fbody) \
                and not re.search(r"\b(?:strcmp|memcmp)\s*\([^;]*scope_key\b", fbody):
            bad.append(f"{path}: {fname} compares the scope's hash without its "
                       f"text (scope_key): two scopes that hash alike would pass")

for pr in sorted((set(PAIRED) | set(EXEMPT)) - seen_pairs):
    bad.append(f"listed but no plan cache holds it: {pr[0]}.{pr[1]}")

if bad:
    print("check-plan-cache-keys: a plan cache trusts a key it does not compare:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-plan-cache-keys: OK -- {caches} plan caches; every hashed key "
      f"is compared with the text it hashes on a hit")
PY
