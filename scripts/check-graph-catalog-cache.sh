#!/usr/bin/env bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# check-graph-catalog-cache.sh -- what a backend caches from pdb_graphs is
# never older than the catalog its transaction may see.
#
# A backend caches the current graph's id and the answer to whether only
# the default graph holds rows (the one-graph fast path, plexaridb.c).
# Kept for the backend's life, those caches go stale: after another
# backend creates a graph and a node in it, this backend would count that
# node in the default graph, and after a graph is dropped and created
# again it would read the old id.
#
#   1. Every write of pdb_graphs tells every backend: a statement-level
#      AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE trigger runs
#      pdb_graph_catalog_changed, which invalidates the table's relcache
#      entry; nothing disables triggers on pdb_graphs.
#   2. The caches hold for a transaction: the store's transaction callback
#      resets them at commit and at abort.
#   3. Within one, they answer one statement: every cache hit first goes
#      through graph_catalog_cache_current, which drops them when the
#      statement is not the one they were filled in (a transaction holding
#      its locks takes no invalidation until it ends); the relcache
#      callback, registered before a cache fills, marks them stale.
#   4. The catalog is read where a query may start, never mid-executor: a
#      Cypher statement resolves both caches as it sets up
#      (cypher_exec_scope_read calls pdb_graph_catalog_refresh first), and
#      the callback only marks them stale for that refresh.  A cache
#      dropped and re-read from inside the count tiers, mid-executor,
#      would answer from a corrupted executor state.  A full cache reset
#      drops nothing: it is answered by an in-place heap read of the two
#      tables, with no query (check-reset-callbacks.sh), and the refresh
#      drops the caches on a pending reset as on a stale one.
#   5. A re-read can come mid-statement, between a caller's SPI query and
#      its reading of the result: graphs_read restores the caller's
#      SPI_tuptable and SPI_processed, and the resolvers read only what it
#      hands back.
#   6. The one-graph fast path holds only while every row is in the default
#      graph: a row trigger on pdb_nodes and on pdb_edges_topology, for an
#      insert outside the default graph and for an update of in_default
#      from true to false, runs pdb_default_graph_departed (the marker in
#      pdb_default_graph_partial, written by departure_record, which the
#      delete's settling of a row it registered also calls), enabled ALWAYS
#      so a replica-role writer
#      fires it too; the fast path's catalog read counts the marker; nothing
#      disables those triggers.  A catalog delete that leaves one graph
#      clears the marker only under an EXCLUSIVE lock on its table, which
#      every departing transaction holds in ROW SHARE until it ends.
#   7. The fast path's count is read in place, under the statement's
#      snapshot: every Cypher statement asks it, so it starts no query
#      (junction_fastpath_catalog calls graph_catalog_rows, which scans
#      under GetActiveSnapshot and refuses where none is set).
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."

python3 - <<'PY'
import re, subprocess, sys

def strip(src):
    src = re.sub(r"/\*.*?\*/", lambda m: "\n" * m.group(0).count("\n"), src, flags=re.S)
    return re.sub(r"//[^\n]*", "", src)

def functions(t):
    out = {}
    for m in re.finditer(r"^(\w+)\s*\([^;{]*\)\s*\{", t, re.M):
        i, depth = m.end() - 1, 0
        for j in range(i, len(t)):
            if t[j] == "{":
                depth += 1
            elif t[j] == "}":
                depth -= 1
                if depth == 0:
                    out[m.group(1)] = t[i:j + 1]
                    break
    return out

bad = []
CRUD = "sql/extension/002_core_crud.sql"
crud = " ".join(open(CRUD).read().split())
if not re.search(r"CREATE TRIGGER \w+ AFTER INSERT OR UPDATE OR DELETE OR TRUNCATE ON pdb_graphs "
                 r"FOR EACH STATEMENT EXECUTE FUNCTION pdb_graph_catalog_changed\(\);", crud):
    bad.append(f"{CRUD}: no statement trigger runs pdb_graph_catalog_changed after every write of pdb_graphs")
for f in subprocess.run(["git", "ls-files", "sql", "src"], capture_output=True, text=True).stdout.split():
    if not f.endswith((".sql", ".c")):
        continue
    t = open(f, encoding="utf-8", errors="replace").read()
    if re.search(r"pdb_graphs\s+DISABLE\s+TRIGGER", t, re.I):
        bad.append(f"{f}: disables a trigger on pdb_graphs")

for tbl in ("pdb_nodes", "pdb_edges_topology"):
    if not re.search(r"CREATE TRIGGER \w+ AFTER INSERT ON " + tbl +
                     r" FOR EACH ROW WHEN \(NOT NEW\.in_default\) "
                     r"EXECUTE FUNCTION pdb_default_graph_departed\(\);", crud):
        bad.append(f"{CRUD}: no row trigger marks an insert into {tbl} outside the default graph")
    if not re.search(r"CREATE TRIGGER \w+ AFTER UPDATE OF in_default ON " + tbl +
                     r" FOR EACH ROW WHEN \(OLD\.in_default AND NOT NEW\.in_default\) "
                     r"EXECUTE FUNCTION pdb_default_graph_departed\(\);", crud):
        bad.append(f"{CRUD}: no row trigger marks an update taking a {tbl} row out of the default graph")
    for ev in ("ins", "upd"):
        if f"ALTER TABLE {tbl} ENABLE ALWAYS TRIGGER zz_pdb_default_graph_departed_{ev};" not in crud:
            bad.append(f"{CRUD}: zz_pdb_default_graph_departed_{ev} on {tbl} is not ENABLE ALWAYS")
for f in subprocess.run(["git", "ls-files", "sql", "src"], capture_output=True, text=True).stdout.split():
    if f.endswith((".sql", ".c")) and re.search(r"DISABLE\s+TRIGGER\s+zz_pdb_default_graph_departed",
                                                 open(f, encoding="utf-8", errors="replace").read(), re.I):
        bad.append(f"{f}: disables a default-graph departure trigger")

PX = "src/engine/storage/plexaridb.c"
px = strip(open(PX).read())
pf = functions(px)
if "pdb_default_graph_partial" not in pf.get("junction_fastpath_catalog", ""):
    bad.append(f"{PX}: the one-graph fast path does not read the default-graph departure marker")
if "FOR KEY SHARE" not in pf.get("departure_record", ""):
    bad.append(f"{PX}: a departure does not hold the marker table until it commits, so a catalog delete can clear the marker past it")
for caller in ("pdb_default_graph_departed", "pdb_departure_settle"):
    if "departure_record()" not in pf.get(caller, ""):
        bad.append(f"{PX}: {caller} records a departure other than through departure_record, which holds the marker table until the transaction ends")
if "default_graph_rederive()" not in pf.get("pdb_graph_catalog_changed", ""):
    bad.append(f"{PX}: a catalog delete does not re-derive the departure marker")
if "IN EXCLUSIVE MODE" not in pf.get("default_graph_rederive", ""):
    bad.append(f"{PX}: the marker is cleared without waiting for the departures in flight")
if not re.search(r"CacheInvalidateRelcacheByRelid\s*\(\s*RelationGetRelid\s*\(\s*trigdata->tg_relation\s*\)\s*\)",
                 pf.get("pdb_graph_catalog_changed", "")):
    bad.append(f"{PX}: pdb_graph_catalog_changed does not invalidate the table's relcache entry")
reset = pf.get("pdb_graph_catalog_caches_reset", "")
for v in ("graph_id_valid = false", "fastpath_cached = false"):
    if v not in reset:
        bad.append(f"{PX}: pdb_graph_catalog_caches_reset does not do `{v}`")
if "graph_store_scope_invalidate" in reset:
    bad.append(f"{PX}: pdb_graph_catalog_caches_reset frees the read scope, which a running scan may hold")
cb = pf.get("graph_catalog_relcache_callback", "")
if "graph_catalog_stale = true" not in cb:
    bad.append(f"{PX}: the relcache callback does not mark the caches stale")
if re.search(r"pdb_graph_catalog_caches_reset|graph_id_valid|fastpath_cached", cb):
    bad.append(f"{PX}: the relcache callback drops the caches where the invalidation is taken "
               "(mid-executor); it may only mark them stale")
ref = pf.get("pdb_graph_catalog_refresh", "")
if not re.search(r"if\s*\(\s*graph_catalog_stale(?:\s*\|\|\s*reset_pending)?\s*\)\s*"
                 r"pdb_graph_catalog_caches_reset\(\)", ref) or \
   "junction_fastpath_catalog()" not in ref:
    bad.append(f"{PX}: pdb_graph_catalog_refresh does not drop stale caches and resolve both")
CX = "src/query/cypher/cypher_exec.c"
cx = functions(strip(open(CX).read()))
sr = cx.get("cypher_exec_scope_read", "")
first = re.search(r"\b\w+\s*\(", sr[1:])
if not first or not first.group(0).startswith("pdb_graph_catalog_refresh"):
    bad.append(f"{CX}: cypher_exec_scope_read does not resolve the graph catalog first (pdb_graph_catalog_refresh)")
arm = pf.get("graph_catalog_cache_arm", "")
if "CacheRegisterRelcacheCallback(graph_catalog_relcache_callback" not in arm or \
   "graph_store_register_xact_callbacks()" not in arm:
    bad.append(f"{PX}: graph_catalog_cache_arm does not register the relcache and transaction callbacks")
cur = pf.get("graph_catalog_cache_current", "")
if not (re.search(r"graph_catalog_stmt\s*!=\s*GetCurrentStatementStartTimestamp\(\)", cur)
        and "graph_id_valid = false" in cur and "fastpath_cached = false" in cur):
    bad.append(f"{PX}: graph_catalog_cache_current does not drop the caches at a new statement")
for name, body in pf.items():
    # a fill must be armed first; a hit must take the invalidations first
    for m in re.finditer(r"\b(graph_id_valid|fastpath_cached)\s*=\s*true\s*;", body):
        a = body.find("graph_catalog_cache_arm()")
        if a < 0 or a > m.start():
            bad.append(f"{PX}: {name} fills a graph-catalog cache before graph_catalog_cache_arm()")
    for m in re.finditer(r"if\s*\(([^)]*\b(?:graph_id_valid|fastpath_cached)\b[^)]*)\)\s*return", body):
        if "graph_catalog_cache_current()" not in m.group(1):
            bad.append(f"{PX}: {name} answers from a graph-catalog cache without graph_catalog_cache_current()")

jf = pf.get("junction_fastpath_catalog", "")
gc = pf.get("graph_catalog_rows", "")
if re.search(r"\b(SPI_\w+|graphs_read|pdb_read_as_owner)\s*\(", jf):
    bad.append(f"{PX}: junction_fastpath_catalog runs a query: every Cypher statement asks it, so it reads the two tables in place (graph_catalog_rows)")
if "graph_catalog_rows(" not in jf:
    bad.append(f"{PX}: junction_fastpath_catalog does not count the catalog's rows through graph_catalog_rows")
if "ActiveSnapshotSet()" not in gc or not re.search(r"table_beginscan\(\s*rel\s*,\s*GetActiveSnapshot\(\)", gc):
    bad.append(f"{PX}: graph_catalog_rows reads not under the statement's snapshot (GetActiveSnapshot, refusing where none is set)")

gr = pf.get("graphs_read", "")
for v in ("SPI_connect()", "SPI_finish()", "SPI_freetuptable(SPI_tuptable)"):
    if v not in gr:
        bad.append(f"{PX}: graphs_read does not leave the caller's SPI result as it found it (`{v}`)")
for fn in ("get_current_graph_id", "junction_fastpath_catalog"):
    if re.search(r"SPI_tuptable|SPI_processed", pf.get(fn, "")):
        bad.append(f"{PX}: {fn} reads the SPI globals after graphs_read, which restored the caller's")

GS = "src/engine/csr/graph_store.c"
gs = strip(open(GS).read())
cbx = functions(gs).get("gs_xact_callback", "")
for ev in ("XACT_EVENT_ABORT", "XACT_EVENT_COMMIT"):
    m = re.search(r"case\s+" + ev + r"\s*:(.*?)break\s*;", cbx, re.S)
    if not m or "pdb_graph_catalog_caches_reset()" not in m.group(1):
        bad.append(f"{GS}: gs_xact_callback does not reset the graph-catalog caches at {ev}")

if bad:
    print("check-graph-catalog-cache: FAIL -- a backend could answer from a graph catalog it no longer sees:")
    for b in bad:
        print("  " + b)
    sys.exit(1)
print("check-graph-catalog-cache: OK (every pdb_graphs write invalidates; the caches hold for a "
      "statement within a transaction)")
PY
