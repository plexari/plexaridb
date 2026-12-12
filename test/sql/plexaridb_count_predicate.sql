-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Test: COUNT aggregation with range predicates in WHERE after WITH
-- Verifies correct evaluation of range predicates on aggregated COUNT values,
-- including negative numbers, floats, grouped counts, and edge cases.
-- The cases follow JanusGraph issues 3641 and 3642 on GitHub.

-- Setup
SELECT pdb_cypher('MATCH (n:CntV) DETACH DELETE n');
SELECT pdb_cypher('CREATE (:CntV {name: "A", grp: "x"})');
SELECT pdb_cypher('CREATE (:CntV {name: "B", grp: "x"})');
SELECT pdb_cypher('CREATE (:CntV {name: "C", grp: "y"})');

-- Section 1: Basic COUNT with range predicates
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c > 0 RETURN c');
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c = 3 RETURN c');
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c <> 0 RETURN c');

-- Section 2: COUNT compared to negative numbers
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c > -1 RETURN c');
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c < -1 RETURN c');
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c >= -999999 RETURN c');
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c = -3 RETURN c');

-- Section 3: COUNT compared to floats
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c > 2.5 RETURN c');
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c > 3.5 RETURN c');

-- Section 4: Grouped COUNT (HAVING pattern)
SELECT pdb_cypher('MATCH (n:CntV) WITH n.grp AS g, COUNT(n) AS c WHERE c > 1 RETURN g, c ORDER BY g');
SELECT pdb_cypher('MATCH (n:CntV) WITH n.grp AS g, COUNT(n) AS c WHERE c <= 1 RETURN g, c');

-- Section 5: Boolean expressions on COUNT
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c > 0 AND c < 10 RETURN c');
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c < 0 OR c > 2 RETURN c');
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE NOT c < 3 RETURN c');

-- Section 6: COUNT compared to NULL (NULL propagation)
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WHERE c > NULL RETURN c');

-- Section 7: Chained WITH
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(n) AS c WITH c WHERE c > 2 RETURN c');

-- Section 8: COUNT(DISTINCT) with range
SELECT pdb_cypher('MATCH (n:CntV) WITH COUNT(DISTINCT n.grp) AS dg WHERE dg > 1 RETURN dg');

-- Section 9: Double-WITH aggregation (nested)
SELECT pdb_cypher('MATCH (n:CntV) WITH n.grp AS g, COUNT(n) AS c WITH SUM(c) AS total WHERE total > 0 RETURN total');

-- Section 10: COUNT on empty result set
SELECT pdb_cypher('MATCH (n:NoSuchLabel351) WITH COUNT(n) AS c WHERE c > -1 RETURN c');  -- label-absent: COUNT over a label no node carries is 0
SELECT pdb_cypher('MATCH (n:NoSuchLabel351) WITH COUNT(n) AS c WHERE c = 0 RETURN c');  -- label-absent: COUNT over a label no node carries is 0

-- Cleanup
SELECT pdb_cypher('MATCH (n:CntV) DETACH DELETE n');
