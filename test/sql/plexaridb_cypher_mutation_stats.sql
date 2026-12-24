-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- The mutation counters a write without RETURN reports, for every write
-- form, as Neo4j's summary counters count them: a create counts the keys of
-- the map it writes (nulls dropped) and the node's distinct labels; SET n.p,
-- REMOVE n.p count one; SET n += map counts each key written and each old
-- key a null removes; SET n = map counts each key written and each old key
-- it drops; SET n:L and REMOVE n:L count a label only where the node gains or
-- loses it; MERGE ... ON CREATE / ON MATCH actions count as their clauses.
-- The statements run in order on one graph, twice: with the batched create
-- paths on, then off, and the two runs must agree.

CREATE TEMP TABLE v521_q (ord int, txt text);
INSERT INTO v521_q VALUES
 (1,  $q$CREATE (:V521A {x: 1, y: 2})$q$),
 (2,  $q$CREATE (:V521A:V521B:V521A {x: 1, y: null})$q$),
 (3,  $q$CREATE (:V521A {k: 1})-[:V521R {w: 1, z: null}]->(:V521B)$q$),
 (4,  $q$UNWIND range(1, 3) AS i CREATE (:V521M {i: i, j: 'x'})$q$),
 (5,  $q$MATCH (a:V521M) WITH collect(a) AS ms UNWIND ms AS m CREATE (m)-[:V521E {w: 1}]->(m)$q$),
 (6,  $q$MERGE (n:V521G {k: 1})$q$),
 (7,  $q$MERGE (n:V521G {k: 2}) ON CREATE SET n.z = 2$q$),
 (8,  $q$MERGE (n:V521G {k: 2}) ON MATCH SET n.z = 3, n.w = 4$q$),
 (9,  $q$MERGE (n:V521G {k: 2}) ON MATCH SET n += {a: 1, b: 2}$q$),
 (10, $q$MERGE (n:V521G {k: 2}) ON MATCH SET n = {k: 2}$q$),
 (11, $q$MERGE (n:V521G {k: 2}) ON MATCH REMOVE n.k$q$),
 (12, $q$MATCH (a:V521A {k: 1}), (b:V521B) MERGE (a)-[r:V521S {w: 5}]->(b)$q$),
 (13, $q$MATCH (n:V521A {x: 1, y: 2}) SET n += {a: 1, b: 2}$q$),
 (14, $q$MATCH (n:V521A {x: 1, y: 2}) SET n += {a: null, c: 3, zz: null}$q$),
 (15, $q$MATCH (n:V521A {x: 1, y: 2}) SET n = {q: 1}$q$),
 (16, $q$MATCH (n:V521A {q: 1}) SET n = {}$q$),
 (17, $q$MATCH ()-[r:V521R]->() SET r += {u: 1, v: 2}$q$),
 (18, $q$MATCH ()-[r:V521R]->() SET r = {u: 9}$q$),
 (19, $q$MATCH (n:V521M) SET n.i = 0$q$),
 (20, $q$MATCH (n:V521M) REMOVE n.j$q$),
 (21, $q$MATCH (n:V521M) SET n:V521L$q$),
 (22, $q$MATCH (n:V521M) DETACH DELETE n$q$),
 -- A label counts only where it changes the node: not one the node already
 -- has, nor the removal of one it lacks.  The counts are Neo4j 5.26's.
 (23, $q$CREATE (:V521N)$q$),
 (24, $q$MATCH (n:V521N) SET n:V521N$q$),
 (25, $q$MATCH (n:V521N) SET n:V521N:V521O$q$),
 (26, $q$MATCH (n:V521N) SET n:V521P:V521P$q$),
 (27, $q$MATCH (n:V521N) REMOVE n:V521Q$q$),
 (28, $q$MATCH (n:V521N) REMOVE n:V521O:V521Q$q$),
 (29, $q$MATCH (n:V521N) REMOVE n:V521P:V521P$q$),
 (30, $q$MATCH (n:V521N) UNWIND [1, 2] AS i SET n:V521T$q$),
 (31, $q$MERGE (n:V521N) ON MATCH SET n:V521N$q$),
 (32, $q$MERGE (n:V521N) ON MATCH SET n:V521U$q$),
 (33, $q$MERGE (n:V521W) ON CREATE SET n:V521W$q$),
 (34, $q$MERGE (n:V521X) ON CREATE SET n:V521Y$q$),
 (35, $q$MATCH (n:V521N) SET n:V521Z REMOVE n:V521Z$q$),
 (36, $q$CREATE (:V521AA:V521AA)$q$),
 (37, $q$MATCH (n:V521AA) REMOVE n:V521AA$q$);

-- Each statement's counters, the nonzero ones, in a fresh graph.
CREATE FUNCTION v521_run() RETURNS TABLE (ord int, txt text, counters jsonb)
LANGUAGE plpgsql AS $f$
DECLARE
    s record;
BEGIN
    PERFORM pdb_cypher('MATCH (n) WHERE any(l IN labels(n) WHERE l STARTS WITH ''V521'') DETACH DELETE n');
    FOR s IN SELECT * FROM v521_q ORDER BY 1 LOOP
        ord := s.ord;
        txt := s.txt;
        SELECT jsonb_object_agg(e.key, e.value)
          INTO counters
          FROM pdb_cypher(s.txt) r, jsonb_each(r::jsonb) e
         WHERE e.key <> '_mutation_stats' AND e.value <> '0'::jsonb;
        RETURN NEXT;
    END LOOP;
END
$f$;

CREATE TEMP TABLE v521_batched AS SELECT * FROM v521_run();
SELECT ord, txt, counters FROM v521_batched ORDER BY ord;

SET plexaridb.create_node_batch = off;
SET plexaridb.create_edge_batch = off;
CREATE TEMP TABLE v521_rowwise AS SELECT * FROM v521_run();
RESET plexaridb.create_node_batch;
RESET plexaridb.create_edge_batch;

-- The row-at-a-time paths count as the batched ones do
SELECT b.ord, b.counters AS batched, w.counters AS rowwise
  FROM v521_batched b JOIN v521_rowwise w USING (ord)
 WHERE b.counters IS DISTINCT FROM w.counters;

-- A label written twice in a pattern is one label: the node holds it once
SELECT pdb_cypher('CREATE (n:V521AB:V521AC:V521AB) RETURN labels(n) AS l');
SELECT pdb_cypher('UNWIND [1, 2] AS i CREATE (n:V521AD:V521AD {i: i}) RETURN labels(n) AS l');
SELECT pdb_cypher('MERGE (n:V521AE:V521AE {k: 1}) RETURN labels(n) AS l');
SELECT pdb_cypher('MATCH (n:V521AB:V521AB) RETURN labels(n) AS l');

SELECT count(*) FROM pdb_cypher('MATCH (n) WHERE any(l IN labels(n) WHERE l STARTS WITH ''V521'') DETACH DELETE n');

-- A write that changes nothing still reports its counters, every one zero,
-- as Neo4j does: a MERGE that matches, a DELETE, SET or REMOVE that finds
-- no row, a FOREACH over an empty list, a CREATE under an UNWIND of none.
SELECT pdb_cypher('MERGE (n:V522M {k: 1})') IS NOT NULL AS created;
CREATE TEMP TABLE v522_q (ord int, txt text);
INSERT INTO v522_q VALUES
 (1, $q$MERGE (n:V522M {k: 1})$q$),
 (2, $q$MERGE (n:V522M {k: 1}) ON CREATE SET n.c = 1$q$),
 (3, $q$MATCH (n:V522Nobody) DELETE n$q$),  -- label-absent: a write that matches nothing counts nothing
 (4, $q$MATCH (n:V522Nobody) DETACH DELETE n$q$),  -- label-absent: a write that matches nothing counts nothing
 (5, $q$MATCH (n:V522Nobody) SET n.p = 1$q$),  -- label-absent: a write that matches nothing counts nothing
 (6, $q$MATCH (n:V522Nobody) REMOVE n.p$q$),  -- label-absent: a write that matches nothing counts nothing
 (7, $q$MATCH (n:V522Nobody) SET n:V522L$q$),  -- label-absent: a write that matches nothing counts nothing
 (8, $q$FOREACH (x IN [] | CREATE (:V522F))$q$),
 (9, $q$UNWIND [] AS x CREATE (:V522U)$q$);
SELECT q.ord, q.txt, count(r.r) AS rows,
       bool_and(r.r::jsonb ? '_mutation_stats') AS stats_row,
       bool_and(NOT EXISTS (SELECT 1 FROM jsonb_each(r.r::jsonb) e
                             WHERE e.key <> '_mutation_stats'
                               AND e.value <> '0'::jsonb)) AS all_zero
  FROM v522_q q
  LEFT JOIN LATERAL pdb_cypher(q.txt) AS r(r) ON true
 GROUP BY q.ord, q.txt ORDER BY q.ord;

-- A procedure call returns its own rows and no stats row
SELECT count(*) > 0 AS rows, bool_or(r::jsonb ? '_mutation_stats') AS stats_row
  FROM pdb_cypher('CALL db.labels()') r;

SELECT count(*) FROM pdb_cypher('MATCH (n:V522M) DETACH DELETE n');
