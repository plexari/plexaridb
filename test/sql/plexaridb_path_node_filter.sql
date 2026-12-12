-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: Path node property filters
-- Verifies: length(p) returns hop count (not JSONB array size),
-- nodes(p)/relationships(p) filters, quantified predicates on paths,
-- bidirectional traversal with node filters, WITH chaining patterns.

-- Setup test graph:
-- Alpha(active,100) -ROAD(10)-> Beta(inactive,200) -ROAD(20)-> Gamma(active,300) -ROAD(30)-> Delta(active,400) -ROAD(15)-> Echo(active,50)
-- Alpha -RAIL(5)-> Gamma (shortcut bypassing Beta)
-- Scoped cleanup: only this file's labels
SET client_min_messages = warning;
DO $$ BEGIN PERFORM pdb_cypher('MATCH (n:PathCity) DETACH DELETE n');
            PERFORM pdb_cypher('MATCH (n:PathTown) DETACH DELETE n'); END $$;
RESET client_min_messages;

SELECT pdb_cypher('CREATE (a:PathCity {name: "Alpha", status: "active", pop: 100}) RETURN a.name');
SELECT pdb_cypher('CREATE (b:PathCity {name: "Beta", status: "inactive", pop: 200}) RETURN b.name');
SELECT pdb_cypher('CREATE (c:PathCity {name: "Gamma", status: "active", pop: 300}) RETURN c.name');
SELECT pdb_cypher('CREATE (d:PathCity {name: "Delta", status: "active", pop: 400}) RETURN d.name');
SELECT pdb_cypher('CREATE (e:PathTown {name: "Echo", status: "active", pop: 50}) RETURN e.name');
SELECT pdb_cypher('MATCH (a:PathCity {name: "Alpha"}), (b:PathCity {name: "Beta"}) CREATE (a)-[:PathRoad {dist: 10}]->(b) RETURN a.name');
SELECT pdb_cypher('MATCH (b:PathCity {name: "Beta"}), (c:PathCity {name: "Gamma"}) CREATE (b)-[:PathRoad {dist: 20}]->(c) RETURN b.name');
SELECT pdb_cypher('MATCH (c:PathCity {name: "Gamma"}), (d:PathCity {name: "Delta"}) CREATE (c)-[:PathRoad {dist: 30}]->(d) RETURN c.name');
SELECT pdb_cypher('MATCH (a:PathCity {name: "Alpha"}), (c:PathCity {name: "Gamma"}) CREATE (a)-[:PathRail {dist: 5}]->(c) RETURN a.name');
SELECT pdb_cypher('MATCH (d:PathCity {name: "Delta"}), (e:PathTown {name: "Echo"}) CREATE (d)-[:PathRoad {dist: 15}]->(e) RETURN d.name');

-- Section 1: length(p) returns hop count, not JSONB array size
\echo '-- Section 1: length(p) hop count'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..3]->(b) RETURN a.name AS src, b.name AS dst, length(p) AS hops ORDER BY dst, hops');

-- Section 2: size(nodes(p)) and size(relationships(p)) return correct counts
\echo '-- Section 2: size(nodes(p)) and size(relationships(p))'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..3]->(b) RETURN b.name AS dst, size(nodes(p)) AS ncnt, size(relationships(p)) AS rcnt ORDER BY dst');

-- Section 3: length(p) filter in WHERE
\echo '-- Section 3: WHERE length(p) = 2'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..3]->(b) WHERE length(p) = 2 RETURN a.name AS src, b.name AS dst');

-- Section 4: all(n IN nodes(p) WHERE ...) filters paths with inactive nodes
\echo '-- Section 4: all(n IN nodes(p) WHERE n.status = active)'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..3]->(b) WHERE all(n IN nodes(p) WHERE n.status = "active") RETURN a.name AS src, b.name AS dst ORDER BY dst');

-- Section 5: none() quantifier on path nodes
\echo '-- Section 5: none(n IN nodes(p) WHERE n.status = inactive)'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..3]->(b) WHERE none(n IN nodes(p) WHERE n.status = "inactive") RETURN a.name AS src, b.name AS dst ORDER BY dst');

-- Section 6: any() quantifier on path nodes
\echo '-- Section 6: any(n IN nodes(p) WHERE n.pop > 350)'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..3]->(b) WHERE any(n IN nodes(p) WHERE n.pop > 350) RETURN a.name AS src, b.name AS dst ORDER BY dst');

-- Section 7: single() quantifier on path nodes
\echo '-- Section 7: single(n IN nodes(p) WHERE n.pop > 350)'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..3]->(b) WHERE single(n IN nodes(p) WHERE n.pop > 350) RETURN a.name AS src, b.name AS dst ORDER BY dst');

-- Section 8: nodes(p) subscript access
\echo '-- Section 8: nodes(p)[0] and nodes(p)[-1]'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..3]->(b) RETURN nodes(p)[0].name AS first, nodes(p)[-1].name AS last ORDER BY last');

-- Section 9: relationships(p) filter
\echo '-- Section 9: all(r IN relationships(p) WHERE r.dist < 25)'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..3]->(b) WHERE all(r IN relationships(p) WHERE r.dist < 25) RETURN a.name AS src, b.name AS dst ORDER BY dst');

-- Section 10: length() on strings and regular lists (non-path)
\echo '-- Section 10: length on non-path values'
SELECT pdb_cypher('RETURN length("hello") AS str_len, length([1,2,3]) AS list_len');

-- Section 11: Destination label + path node filter
\echo '-- Section 11: dst label + path node filter'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..4]->(b:PathTown) WHERE all(n IN nodes(p) WHERE n.status = "active") RETURN a.name AS src, b.name AS dst, length(p) AS hops');

-- Section 12: WITH chaining + nodes(p) filter
\echo '-- Section 12: WITH chaining + nodes(p)'
SELECT pdb_cypher('MATCH p = (a:PathCity {name: "Alpha"})-[*1..3]->(b) WITH p, a, b, nodes(p) AS ns WHERE size(ns) > 2 RETURN a.name AS src, b.name AS dst, size(ns) AS ncnt ORDER BY dst');

-- Cleanup
SELECT pdb_cypher('MATCH (n:PathCity) DETACH DELETE n');
SELECT pdb_cypher('MATCH (n:PathTown) DETACH DELETE n');
