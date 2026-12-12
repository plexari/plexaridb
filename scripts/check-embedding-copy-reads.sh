#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-embedding-copy-reads.sh -- a similarity over a node reads the node's
# property, and the store keeps no copy of pdb_node_embeddings to answer
# one from.
#
# A copy of pdb_node_embeddings kept in the store, written by a build,
# would answer a similarity from a value other than the property the
# query names, and not under the query's snapshot: a write since the
# build would go unseen, a transaction older than the build would see a
# later value, and where the property and the copy differed the copy
# would decide.  The store therefore keeps no such copy, and no setting,
# reader or SQL function for one may exist.
#
#   1. No tracked file (source, SQL, test, doc, bench, example) names the
#      settings, store-section identifiers, reader plumbing or SQL
#      functions of that copy (the list in the Python below).  The
#      CHANGELOG, HISTORY.md and specs/, which record history, and this
#      script are exempt.
#   2. The store declares the section retired: flag 0x20 is defined as
#      GRAPH_STORE_FLAG_RETIRED_0x20, no build sets it, a build writes the
#      header's two section sizes as 0, and graph_store_load, given a base
#      that an earlier engine wrote with the flag (the base is the only
#      copy of the edges, so it must still load), skips the section by
#      those two sizes.  It refuses such a file only when the sizes do not
#      fit the file.
#   3. No function that rewrites the planner's residual WHERE
#      (residual_where = f(...) in cypher_planner.c), nor a static function
#      it calls, reads a similarity (cosineSimilarity, euclideanDistance),
#      so the predicate stays in the Filter.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, subprocess, sys

bad = []
SELF = "scripts/check-embedding-copy-reads.sh"

# 1. the retired names
RETIRED = [
    r"csr_co_locate_embeddings", r"expand_sim_pushdown", r"expand_sim_consume_filter",
    r"reader_sim_drops?", r"reader_sim_drop_count", r"has_embeddings",
    r"pdb_graph_reader_test_csr_embed", r"graph_store_get_node_embedding",
    r"graph_store_has_embeddings", r"graph_store_has_full_embedding_coverage",
    r"graph_store_get_embedding_dim", r"GRAPH_STORE_FLAG_EMBEDDINGS",
    r"GR_CAP_EMBEDDING_FETCH", r"need_embedding",
    r"embedding_csr_indices", r"co_locate_emb", r"sim_metric", r"CypherSimMetric",
    r"CYP_SIM_[A-Z]+", r"sim_query_(?:vector|dim|param_name)",
    r"sim_threshold(?:_param_name)?", r"try_push_similarity_predicate",
    r"csr_co_location_demo", r"graph_reader_embed",
]
# In C, also the reader-state field the section was mapped into (elsewhere
# the word names the pdb_node_embeddings table).
RETIRED_SRC = [r"(?<!pdb_)node_embeddings"]
NAMES = re.compile(r"\b(?:" + "|".join(RETIRED) + r")\b")
NAMES_SRC = re.compile(r"\b(?:" + "|".join(RETIRED + RETIRED_SRC) + r")\b")
files = subprocess.run(["git", "ls-files"], capture_output=True, text=True).stdout.split("\n")
seen = 0
for f in files:
    if not f or f == SELF or f in ("CHANGELOG.md", "HISTORY.md") or f.startswith("specs/"):
        continue
    try:
        t = open(f, encoding="utf-8").read()
    except (UnicodeDecodeError, IsADirectoryError, FileNotFoundError):
        continue
    seen += 1
    for m in (NAMES_SRC if f.startswith("src/") else NAMES).finditer(t):
        bad.append(f"{f}:{t.count(chr(10), 0, m.start()) + 1}: names {m.group(0)}")
    for m in NAMES.finditer(f):
        bad.append(f"{f}: its path names {m.group(0)}")

def strip_comments(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(t):
    out = {}
    for m in re.finditer(r"\n(?:static\s+)?[A-Za-z_][\w \*]*\n([a-z_][a-z0-9_]*)\s*\(([^)]*)\)\s*\{", t):
        start = m.end()
        depth, i = 1, start
        while depth and i < len(t):
            depth += {"{": 1, "}": -1}.get(t[i], 0)
            i += 1
        out[m.group(1)] = t[start:i]
    return out

# 2. the store declares the section retired
STORE = "src/engine/csr/graph_store.c"
store = strip_comments(open(STORE, encoding="utf-8").read())
if not re.search(r"#define\s+GRAPH_STORE_FLAG_RETIRED_0x20\s+0x20\b", store):
    bad.append(f"{STORE}: flag 0x20 is not declared retired (GRAPH_STORE_FLAG_RETIRED_0x20)")
for m in re.finditer(r"flags\s*\|=\s*GRAPH_STORE_FLAG_RETIRED_0x20", store):
    bad.append(f"{STORE}:{store.count(chr(10), 0, m.start()) + 1}: a build sets the retired flag 0x20")
for fld in ("retired_dim", "retired_count"):
    for m in re.finditer(r"->" + fld + r"\s*=(?!=)\s*([^;]*);", store):
        if m.group(1).strip() != "0":
            bad.append(f"{STORE}:{store.count(chr(10), 0, m.start()) + 1}: "
                       f"{fld} is written {m.group(1).strip()}, not 0")
    if not re.search(r"->" + fld + r"\s*=\s*0\s*;", store):
        bad.append(f"{STORE}: no build writes {fld} as 0")
sf = functions(store)
load = sf.get("graph_store_load", "")
# the accounting: after the edge-id section, a block on the flag that
# aligns to 4 and advances by count int32s and count x dim float4s
acct = next((m for m in re.finditer(r"if\s*\(\s*flags\s*&\s*GRAPH_STORE_FLAG_RETIRED_0x20\s*\)\s*\{(.*?)\n    \}",
                                    load, re.S) if "CSR_ALIGN_TO" in m.group(1)), None)
if not acct:
    bad.append(f"{STORE}: graph_store_load has no block that accounts the retired section's bytes")
else:
    body = acct.group(1)
    need = [r"offset\s*=\s*CSR_ALIGN_TO\s*\(\s*offset\s*,\s*4\s*\)",
            r"offset\s*\+=\s*\(size_t\)\s*hdr->retired_count\s*\*\s*sizeof\s*\(\s*int32\s*\)",
            r"offset\s*\+=\s*\(size_t\)\s*hdr->retired_count\s*\*\s*\(size_t\)\s*hdr->retired_dim\s*\*\s*sizeof\s*\(\s*float4\s*\)"]
    for n in need:
        if not re.search(n, body):
            bad.append(f"{STORE}: the retired section's block does not account its bytes ({n})")
    eidx = re.search(r"edge_index_count\s*\*\s*sizeof\s*\(\s*int64\s*\)", load)
    if eidx and acct.start() < eidx.start():
        bad.append(f"{STORE}: the retired section is accounted before the edge-id section it followed")
# every refusal on the flag is a refusal of sizes it cannot account for
for m in re.finditer(r"if\s*\(([^{;]*GRAPH_STORE_FLAG_RETIRED_0x20[^{;]*)\)\s*\{([^}]*)\}", load, re.S):
    cond, blk = m.group(1), m.group(2)
    sizes_bad = (re.search(r"retired_(dim|count)\s*<=\s*0", cond) or
                 re.search(r"if\s*\(\s*offset\s*>\s*\(size_t\)\s*st\.st_size\s*\)\s*\{[^{]*$", blk))
    if "return false" in blk and not sizes_bad:
        bad.append(f"{STORE}: graph_store_load refuses a base for flag 0x20 alone "
                   "(map it, its bytes accounted)")

# 3. the planner's residual WHERE
PLANNER = "src/query/cypher/cypher_planner.c"
planner = strip_comments(open(PLANNER, encoding="utf-8").read())
funcs = functions(planner)
rewriters = set(re.findall(r"residual_where\s*=\s*([a-z_][a-z0-9_]*)\s*\(", planner))
if not rewriters:
    bad.append(f"{PLANNER}: no residual_where rewriter found; the pattern no longer matches")
SIM = re.compile(r"cosineSimilarity|euclideanDistance")
for r in sorted(rewriters):
    body = funcs.get(r, "")
    reach = [r] + [c for c in set(re.findall(r"\b([a-z_][a-z0-9_]*)\s*\(", body))
                   if c in funcs and c != r]
    for fn in reach:
        if SIM.search(funcs.get(fn, "")):
            bad.append(f"{PLANNER}: {r} rewrites the residual WHERE and "
                       f"{'reads' if fn == r else 'calls ' + fn + ', which reads'} a similarity")

if bad:
    print("check-embedding-copy-reads: FAIL -- the retired embedding copy is named, "
          "the store sets or misreads its section, or a similarity leaves the Filter:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print(f"check-embedding-copy-reads: OK ({seen} tracked files name nothing retired; "
      f"flag 0x20 never set, mapped with its bytes accounted; {len(rewriters)} residual-WHERE "
      "rewriters read no similarity)")
PY
