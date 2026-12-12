#!/usr/bin/env python3
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

"""Pathology sweep: ordinary query shapes the LDBC harness never runs, timed
warm on the bench (bench/snb/harness.py PG), 20 s cap.  Usage:
    bench/snb/.venv/bin/python bench/snb/pathology_sweep.py out.json
Rerun after executor changes; the dated artifacts live in
bench/comparisons/."""
import json, sys, time, psycopg2
import os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from harness import PG

P = 4398046682879          # harness person (node_id == inline id)
POST = 2142633
CAP_MS = 20000

c = psycopg2.connect(**PG); c.autocommit = True; k = c.cursor()
k.execute("SET max_parallel_workers_per_gather = 0")
k.execute("SET plexaridb.expand_csr_topology = on")  # as the harness runs: the fast paths that read the count store or the CSR are gated on this (default off)
k.execute(f"SET statement_timeout = '{CAP_MS}ms'")

def cy(q):
    k.execute("SELECT plexaridb.pdb_cypher(%s)", (q,))
    return [json.loads(r[0]) if isinstance(r[0], str) else r[0] for r in k.fetchall()]

# derive a friend and a friend-of-friend so shortest-path shapes have real endpoints
F1 = cy(f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN f.id AS id ORDER BY f.id LIMIT 1")[0]["id"]
F2 = cy(f"MATCH (p:Person {{id: {P}}})-[:KNOWS*2..2]-(f) WHERE NOT (p)-[:KNOWS]-(f) AND f.id <> {P} RETURN f.id AS id ORDER BY f.id LIMIT 1")[0]["id"]
print("F1", F1, "F2", F2, file=sys.stderr)

SHAPES = [
 ("scan STARTS WITH count", f"MATCH (p:Person) WHERE p.firstName STARTS WITH 'Jo' RETURN count(p) AS n"),
 ("scan CONTAINS count", f"MATCH (p:Person) WHERE p.lastName CONTAINS 'ann' RETURN count(p) AS n"),
 ("scan prop equality count", f"MATCH (p:Person) WHERE p.firstName = 'Joe' RETURN count(p) AS n"),
 ("scan prop equality LIMIT", f"MATCH (p:Person) WHERE p.gender = 'female' RETURN p.id AS id LIMIT 5"),
 ("scan LIMIT no order", f"MATCH (p:Person) RETURN p.id AS id LIMIT 5"),
 ("scan LIMIT above the old cap (Comment 100k)", f"MATCH (m:Comment) RETURN m.id AS id LIMIT 100000"),
 ("scan group by (Person.gender)", f"MATCH (p:Person) RETURN p.gender AS g, count(*) AS n"),
 ("label count (Comment)", f"MATCH (m:Comment) RETURN count(m) AS n"),
 ("IN-list anchor", f"MATCH (p:Person) WHERE p.id IN [{P}, {F1}, {F2}] RETURN p.firstName AS fn"),
 ("UNWIND anchors + hop count", f"UNWIND [{P}, {F1}, {F2}] AS pid MATCH (p:Person {{id: pid}})-[:KNOWS]-(f) RETURN pid, count(f) AS n"),
 ("two anchors (cartesian)", f"MATCH (a:Person {{id: {P}}}), (b:Person {{id: {F2}}}) RETURN a.firstName AS a, b.firstName AS b"),
 ("shortestPath friend (1 hop)", f"MATCH p = shortestPath((a:Person {{id: {P}}})-[:KNOWS*..6]-(b:Person {{id: {F1}}})) RETURN length(p) AS l"),
 ("shortestPath fof (2 hops)", f"MATCH p = shortestPath((a:Person {{id: {P}}})-[:KNOWS*..6]-(b:Person {{id: {F2}}})) RETURN length(p) AS l"),
 ("allShortestPaths fof", f"MATCH p = allShortestPaths((a:Person {{id: {P}}})-[:KNOWS*..6]-(b:Person {{id: {F2}}})) RETURN count(p) AS n"),
 ("group by two keys", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN f.gender AS g, f.browserUsed AS b, count(*) AS n"),
 ("order by aggregate", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f)<-[:HAS_CREATOR]-(m) RETURN f.id AS id, count(m) AS c ORDER BY c DESC, id LIMIT 5"),
 ("UNION two anchored", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN f.id AS id UNION MATCH (p:Person {{id: {F1}}})-[:KNOWS]-(f) RETURN f.id AS id"),
 ("pattern comprehension", f"MATCH (p:Person {{id: {P}}}) RETURN size([(p)-[:KNOWS]-(f) | f.firstName]) AS n"),
 ("COUNT{} per friend", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN f.id AS id, COUNT {{ (f)<-[:HAS_CREATOR]-() }} AS msgs ORDER BY msgs DESC, id LIMIT 5"),
 ("EXISTS{} filter", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) WHERE EXISTS {{ (f)-[:WORKS_AT]->() }} RETURN count(f) AS n"),
 ("OPTIONAL MATCH null-aware counts", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) OPTIONAL MATCH (f)-[:STUDY_AT]->(u) RETURN count(f) AS f, count(u) AS u"),
 ("paging SKIP/LIMIT", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN f.id AS id ORDER BY f.id SKIP 10 LIMIT 10"),
 ("untyped hop by label", f"MATCH (p:Person {{id: {P}}})--(x) RETURN labels(x)[0] AS l, count(*) AS n ORDER BY l"),
 ("untyped 2-hop from post", f"MATCH (m:Post {{id: {POST}}})--(x)--(y) RETURN count(*) AS n"),
 ("label disjunction WHERE", f"MATCH (p:Person {{id: {P}}})<-[:HAS_CREATOR]-(m) WHERE m:Post OR m:Comment RETURN count(m) AS n"),
 ("var-expand ALL(rel pred)", f"MATCH (p:Person {{id: {P}}})-[r:KNOWS*1..2]-(f) WHERE ALL(x IN r WHERE x.creationDate > '2010-01-01') RETURN count(DISTINCT f) AS n"),
 ("var-expand *1..4 count distinct", f"MATCH (p:Person {{id: {P}}})-[:KNOWS*1..4]-(f) RETURN count(DISTINCT f) AS n"),
 ("var-expand exact window *3..3 (trails)", f"MATCH (p:Person {{id: {P}}})-[:KNOWS*3..3]-(f) RETURN count(f) AS n"),
 ("hop + date predicate count", f"MATCH (p:Person {{id: {P}}})<-[:HAS_CREATOR]-(m) WHERE m.creationDate > '2012-01-01' RETURN count(m) AS n"),
 ("string fns projection", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN toUpper(f.firstName) AS u, size(f.lastName) AS s ORDER BY u, s LIMIT 5"),
 ("CASE + sum", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN sum(CASE WHEN f.gender = 'male' THEN 1 ELSE 0 END) AS males"),
 ("sum/coalesce over hop prop", f"MATCH (p:Person {{id: {P}}})<-[:HAS_CREATOR]-(m) RETURN sum(coalesce(m.length, 0)) AS total, avg(m.length) AS avg"),
 ("size(collect())", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN size(collect(f)) AS n"),
 ("collect(DISTINCT)", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN size(collect(DISTINCT f.firstName)) AS n"),
 ("RETURN DISTINCT prop", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN DISTINCT f.gender AS g ORDER BY g"),
 ("two-key sort LIMIT", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN f.id AS id ORDER BY f.lastName, f.firstName LIMIT 10"),
 ("hop sorted by hot column", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) RETURN f.id AS id ORDER BY f.creationDate DESC LIMIT 3"),
 ("WITH ORDER LIMIT then hop count", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) WITH f ORDER BY f.birthday LIMIT 5 MATCH (f)<-[:HAS_CREATOR]-(m) RETURN f.id AS id, count(m) AS n ORDER BY id"),
 ("IS NOT NULL filter", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) WHERE f.gender IS NOT NULL RETURN count(f) AS n"),
 ("map projection", f"MATCH (p:Person {{id: {P}}}) RETURN p {{ .firstName, .lastName }} AS m"),
 ("reply tree *1..5 count", f"MATCH (m:Post {{id: {POST}}})<-[:REPLY_OF*1..5]-(c) RETURN count(c) AS n"),
 ("3-hop mixed types group", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f)-[:IS_LOCATED_IN]->(c:Place)-[:IS_PART_OF]->(co:Place) RETURN co.name AS country, count(*) AS n ORDER BY n DESC, country LIMIT 5"),
 ("fof anti-join count distinct", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f)-[:KNOWS]-(fof) WHERE NOT (p)-[:KNOWS]-(fof) AND fof.id <> {P} RETURN count(DISTINCT fof) AS n"),
 ("regex filter", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f) WHERE f.firstName =~ '^J.*' RETURN count(f) AS n"),
 ("likes count", f"MATCH (p:Person {{id: {P}}})-[:LIKES]->(m) RETURN count(m) AS n"),
 ("sort by edge property", f"MATCH (p:Person {{id: {P}}})-[l:LIKES]->(m) RETURN m.id AS id ORDER BY l.creationDate DESC, id LIMIT 10"),
 ("shared-interest persons top10", f"MATCH (p:Person {{id: {P}}})-[:HAS_INTEREST]->(t:Tag)<-[:HAS_INTEREST]-(o:Person) WHERE o.id <> {P} RETURN o.id AS id, count(t) AS c ORDER BY c DESC, id LIMIT 10"),
 ("forum moderator reverse anchor", f"MATCH (f:Forum)-[:HAS_MODERATOR]->(p:Person {{id: {P}}}) RETURN count(f) AS n"),
 ("forum members count distinct (ref)", f"MATCH (p:Person {{id: {P}}})<-[:HAS_MEMBER]-(f:Forum)-[:HAS_MEMBER]->(o) RETURN count(DISTINCT o) AS n"),
 ("with distinct then count (ref)", f"MATCH (p:Person {{id: {P}}})-[:KNOWS]-(f)<-[:HAS_CREATOR]-(m) WITH DISTINCT f RETURN count(f) AS n"),
 ("global degree top5 (KNOWS)", f"MATCH (p:Person)-[:KNOWS]-(f) RETURN p.id AS id, count(f) AS d ORDER BY d DESC, id LIMIT 5"),
 ("global tag popularity top10", f"MATCH (t:Tag)<-[:HAS_TAG]-(m) RETURN t.name AS tag, count(m) AS n ORDER BY n DESC, tag LIMIT 10"),
 ("global forum size top5", f"MATCH (f:Forum)-[:HAS_MEMBER]->(p) RETURN f.id AS id, count(p) AS n ORDER BY n DESC, id LIMIT 5"),
]

out = {}
for name, q in SHAPES:
    rec = {"cypher": q}
    times = []
    for r in range(2):
        t0 = time.perf_counter()
        try:
            rows = cy(q)
            ms = (time.perf_counter() - t0) * 1000
            times.append(round(ms, 1))
            rec["rows"] = len(rows); rec["first"] = rows[0] if rows else None
        except Exception as e:
            msg = str(e).split("\n")[0]
            rec["error"] = "TIMEOUT > 20 s" if "statement timeout" in msg else msg
            times.append(None)
            c.rollback()
            break
    rec["cold_ms"], rec["warm_ms"] = (times + [None, None])[:2]
    out[name] = rec
    flag = "  <-- FLAG" if (rec.get("error") or (rec["warm_ms"] or 0) > 500) else ""
    print(f"{name:40s} cold={rec['cold_ms']} warm={rec['warm_ms']} rows={rec.get('rows')} {rec.get('error','')}{flag}", file=sys.stderr, flush=True)

json.dump({"F1": F1, "F2": F2, "results": out}, open(sys.argv[1], "w"), indent=1, default=str)
