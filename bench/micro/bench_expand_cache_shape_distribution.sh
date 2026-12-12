#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# The per-Expand SPI plan cache: how many distinct shapes a representative
# Cypher workload produces, and the cache's hit rate.
#
# Drives a synthetic LDBC-shaped graph (Persons + KNOWS + Posts +
# HAS_CREATOR + LIKES) through 10 representative MATCH patterns
# inspired by LDBC SNB IC1/IC2/IC5/IC11.  All queries run in a single
# psql session so the per-backend cache accumulates state.
#
# Outputs:
#   - Cache stats after warmup (1st pass): builds = first-call misses
#   - Cache stats after hot run (Nth pass): hits should dominate
#   - Per-shape-class hit rate via differential GUC sweep:
#       run with cache enabled (default): collect baseline timings
#       run forced dynamic: collect comparison timings
#
# Decision rule:
#   - <50 distinct shapes covering ≥95% of the Expand calls that reach
#     the cache → the cache's coarse key is sufficient
#   - shapes explode → the key needs refining (e.g. a hash of the
#     predicate's syntax tree)
#
# Note: many Cypher queries are answered before the cache is reached (by
# the GAI (graph adjacency index) over the mapped store, the single-source
# typed cache, or multi-hop collapse), so low absolute counts are
# expected and correct.  The point is to verify the cache *does* fire on
# the queries it should fire on, and that shapes collapse.

set +e

CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
LABEL_PREFIX="ECM4_$$"

run_psql() {
    docker exec -i "$CONTAINER" gosu postgres psql -d plexaridb -v ON_ERROR_STOP=0 "$@"
}

echo "=== Rung 1 M4 measurement: Expand cache shape distribution ==="
echo "Container: $CONTAINER"
echo "Label prefix: $LABEL_PREFIX"
echo ""

# Cleanup any prior runs
run_psql -c "
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}_Person', '${LABEL_PREFIX}_Post']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}_Person', '${LABEL_PREFIX}_Post'];
" > /dev/null 2>&1

# Build a tiny graph: 50 Persons, ~200 KNOWS edges, 100 Posts, HAS_CREATOR, LIKES
echo "Loading synthetic graph (50 Persons, ~200 KNOWS, 100 Posts)..."
run_psql -q <<EOF > /dev/null 2>&1
DO \$\$
DECLARE
    i int;
    j int;
    p1 int;
    p2 int;
BEGIN
    -- Persons
    FOR i IN 1..50 LOOP
        PERFORM pdb_cypher('CREATE (p:${LABEL_PREFIX}_Person {id: ' || i || ', firstName: "P' || i || '", country: "C' || (i % 5) || '"})');
    END LOOP;

    -- KNOWS edges (sparse random graph)
    FOR i IN 1..50 LOOP
        FOR j IN 1..4 LOOP
            p2 := ((i + j * 7) % 50) + 1;
            IF p2 != i THEN
                PERFORM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person {id: ' || i || '}), (b:${LABEL_PREFIX}_Person {id: ' || p2 || '}) CREATE (a)-[:${LABEL_PREFIX}_KNOWS]->(b)');
            END IF;
        END LOOP;
    END LOOP;

    -- Posts + HAS_CREATOR
    FOR i IN 1..100 LOOP
        PERFORM pdb_cypher('CREATE (p:${LABEL_PREFIX}_Post {id: ' || (1000 + i) || ', content: "Post' || i || '"})');
        p1 := (i % 50) + 1;
        PERFORM pdb_cypher('MATCH (p:${LABEL_PREFIX}_Post {id: ' || (1000 + i) || '}), (a:${LABEL_PREFIX}_Person {id: ' || p1 || '}) CREATE (a)-[:${LABEL_PREFIX}_HAS_CREATOR]->(p)');
    END LOOP;

    -- LIKES (each Person likes a few Posts)
    FOR i IN 1..50 LOOP
        FOR j IN 1..3 LOOP
            PERFORM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person {id: ' || i || '}), (p:${LABEL_PREFIX}_Post {id: ' || (1000 + ((i * 3 + j) % 100) + 1) || '}) CREATE (a)-[:${LABEL_PREFIX}_LIKES]->(p)');
        END LOOP;
    END LOOP;
END;
\$\$;
EOF

echo "Graph loaded.  Running measurement workload..."
echo ""

# All queries + stats sampling in a single session so the cache accumulates
run_psql <<EOF
\\timing on
SELECT pdb_expand_cache_clear();

-- Stats after fresh start
SELECT 'baseline' AS stage, pdb_expand_cache_stats();

-- ============================================================
-- 10 representative shapes, run 5 times each (warmup + 4 hot)
-- ============================================================

-- Shape 1: 1-hop multi-source RIGHT with dst label (no predicates)
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person) MATCH (a)-[:${LABEL_PREFIX}_KNOWS]->(b:${LABEL_PREFIX}_Person) RETURN a.id, b.id');
    END LOOP;
END;
\$\$;

-- Shape 2: same as 1 but BOTH direction (defeats single-source typed cache)
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person) MATCH (a)-[:${LABEL_PREFIX}_KNOWS]-(b:${LABEL_PREFIX}_Person) RETURN a.id, b.id');
    END LOOP;
END;
\$\$;

-- Shape 3: same as 1 but LEFT direction
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person) MATCH (a)<-[:${LABEL_PREFIX}_KNOWS]-(b:${LABEL_PREFIX}_Person) RETURN a.id, b.id');
    END LOOP;
END;
\$\$;

-- Shape 4: HAS_CREATOR (different edge type → different shape)
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person) MATCH (a)-[:${LABEL_PREFIX}_HAS_CREATOR]->(p:${LABEL_PREFIX}_Post) RETURN a.id, p.id');
    END LOOP;
END;
\$\$;

-- Shape 5: LIKES (yet another edge type)
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person) MATCH (a)-[:${LABEL_PREFIX}_LIKES]->(p:${LABEL_PREFIX}_Post) RETURN a.id, p.id');
    END LOOP;
END;
\$\$;

-- Shape 6: BOTH HAS_CREATOR (different shape from 4 — direction is BOTH)
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person) MATCH (a)-[:${LABEL_PREFIX}_HAS_CREATOR]-(p:${LABEL_PREFIX}_Post) RETURN a.id, p.id');
    END LOOP;
END;
\$\$;

-- Shape 7: 2-hop chain (multi-hop collapse handles it; should NOT reach M3 cache)
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person)-[:${LABEL_PREFIX}_KNOWS]->(b:${LABEL_PREFIX}_Person)-[:${LABEL_PREFIX}_KNOWS]->(c:${LABEL_PREFIX}_Person) RETURN a.id, c.id LIMIT 50');
    END LOOP;
END;
\$\$;

-- Shape 8: same as 1 but no dst label (different shape — has_legacy_dst_label flag flips)
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person) MATCH (a)-[:${LABEL_PREFIX}_KNOWS]->(b) RETURN a.id, b.id');
    END LOOP;
END;
\$\$;

-- Shape 9: KNOWS + LIKES wildcard edge (no edge type filter — different shape)
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person) MATCH (a)-->(b) RETURN a.id, b.id LIMIT 50');
    END LOOP;
END;
\$\$;

-- Shape 10: pushed WHERE on dst (shape is INELIGIBLE; cache should not fire)
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person) MATCH (a)-[:${LABEL_PREFIX}_KNOWS]->(b:${LABEL_PREFIX}_Person) WHERE b.country = "C0" RETURN a.id, b.id');
    END LOOP;
END;
\$\$;

-- =====================================================================
-- M3.5 closure-bound shapes (eligible after the M3.5 commit; previously
-- excluded by expand_plan_cache_eligible).  Pre-binds the destination
-- variable in a separate MATCH, then expands into it — single-Expand
-- chain that multi-hop collapse can't fuse and the existing typed cache
-- can't claim (closure disqualifies it).  This is the exact pattern
-- the prerequisite bug fix (commit 25154814) was about.
-- =====================================================================

-- Shape 11: closure RIGHT — same shape across iterations (same dst pre-bind)
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person {id: 1}), (b:${LABEL_PREFIX}_Person {id: 2}) MATCH (a)-[:${LABEL_PREFIX}_KNOWS]->(b) RETURN b.id');
    END LOOP;
END;
\$\$;

-- Shape 12: closure RIGHT, varying dst literals — should hit the same
-- cache entry as shape 11 (dst IDs are parameterized as \$3 in M3.5).
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person {id: 1}), (b:${LABEL_PREFIX}_Person {id: ' || (1 + i) || '}) MATCH (a)-[:${LABEL_PREFIX}_KNOWS]->(b) RETURN b.id');
    END LOOP;
END;
\$\$;

-- Shape 13: closure BOTH — different shape from 11/12 (direction flips).
DO \$\$
BEGIN
    FOR i IN 1..5 LOOP
        PERFORM count(*) FROM pdb_cypher('MATCH (a:${LABEL_PREFIX}_Person {id: 1}), (b:${LABEL_PREFIX}_Person {id: 2}) MATCH (a)-[:${LABEL_PREFIX}_KNOWS]-(b) RETURN b.id');
    END LOOP;
END;
\$\$;

\\timing off

-- Final stats
SELECT 'final' AS stage, pdb_expand_cache_stats();
EOF

echo ""
echo "=== Cleanup ==="
run_psql -c "
DELETE FROM pdb_edges WHERE from_node IN (SELECT node_id FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}_Person', '${LABEL_PREFIX}_Post']);
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['${LABEL_PREFIX}_Person', '${LABEL_PREFIX}_Post'];
" > /dev/null 2>&1

echo ""
echo "=== M4 interpretation ==="
echo "  entries  = distinct shapes seen (target: <50 for coarse-key sufficiency)"
echo "  hit_rate = (hits) / (hits + misses)"
echo "             >0.5 means most repeats land on cache (5 calls per shape, expect 4 hits + 1 build)"
echo "             ~0.0 means cache rarely fires — most queries handled by higher tiers"
echo "  builds   = how many distinct prepared plans we created"
echo "             should equal entries"
