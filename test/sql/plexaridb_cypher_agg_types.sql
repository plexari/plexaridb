-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Tests mixed-type aggregation, CASE over aggregates, and DETACH DELETE.
-- Aggregates over values of different types return each value in its own
-- type rather than raising a type error.
-- Covers min and max on strings, several aggregates in one query, CASE WHEN
-- with a different aggregate in each branch, and DETACH DELETE across edge
-- types.

-- ============================================================================
-- Section 1: test data
-- ============================================================================

SELECT pdb_cypher('CREATE (i:AggItem {name: "apple", price: 10, category: "fruit"}) RETURN i.name AS n');
SELECT pdb_cypher('CREATE (i:AggItem {name: "banana", price: 5, category: "fruit"}) RETURN i.name AS n');
SELECT pdb_cypher('CREATE (i:AggItem {name: "cherry", price: 8, category: "fruit"}) RETURN i.name AS n');
SELECT pdb_cypher('CREATE (i:AggItem {name: "chair", price: 100, category: "furniture"}) RETURN i.name AS n');
SELECT pdb_cypher('CREATE (i:AggItem {name: "desk", price: 200, category: "furniture"}) RETURN i.name AS n');
SELECT pdb_cypher('CREATE (i:AggItem {name: "sofa", price: 300, category: "furniture"}) RETURN i.name AS n');

-- ============================================================================
-- Section 2: max and min on strings return the string, not a number
-- ============================================================================

-- max and min over string values, with no grouping.
SELECT pdb_cypher('MATCH (i:AggItem) RETURN max(i.name) AS mx, min(i.name) AS mn');

-- max and min over strings, grouped.
SELECT pdb_cypher('MATCH (i:AggItem) RETURN i.category AS cat, max(i.name) AS mx, min(i.name) AS mn ORDER BY i.category');

-- max over a string and max over a number in the same query.
SELECT pdb_cypher('MATCH (i:AggItem) RETURN i.category AS cat, max(i.name) AS mx_name, max(i.price) AS mx_price ORDER BY i.category');

-- ============================================================================
-- Section 3: several aggregates in one query each keep their own result
-- ============================================================================

-- sum, max, min and count, grouped.
SELECT pdb_cypher('MATCH (i:AggItem) RETURN i.category AS cat, sum(i.price) AS total, max(i.price) AS hi, min(i.price) AS lo, count(i) AS cnt ORDER BY i.category');

-- sum and avg together.
SELECT pdb_cypher('MATCH (i:AggItem) RETURN i.category AS cat, sum(i.price) AS total, avg(i.price) AS average ORDER BY i.category');

-- sum, max, min and count without grouping.
SELECT pdb_cypher('MATCH (i:AggItem) RETURN sum(i.price) AS total, max(i.price) AS hi, min(i.price) AS lo, count(i) AS cnt');

-- Several aggregates in a WITH clause.
SELECT pdb_cypher('MATCH (i:AggItem) WITH i.category AS cat, sum(i.price) AS total, max(i.price) AS mx RETURN cat, total, mx ORDER BY cat');

-- ============================================================================
-- Section 4: CASE WHEN with aggregate functions
-- ============================================================================

-- CASE around a single aggregate.
SELECT pdb_cypher('MATCH (i:AggItem) RETURN CASE WHEN true THEN sum(i.price) ELSE 0 END AS total');

-- CASE with a different aggregate, of a different type, in each branch.
SELECT pdb_cypher('
  MATCH (i:AggItem)
  RETURN i.category AS cat,
         CASE WHEN i.category = "fruit" THEN sum(i.price) ELSE max(i.name) END AS result
  ORDER BY i.category
');

-- CASE choosing between count and sum.
SELECT pdb_cypher('
  MATCH (i:AggItem)
  RETURN i.category AS cat,
         CASE WHEN i.category = "furniture" THEN count(i) ELSE sum(i.price) END AS result
  ORDER BY i.category
');

-- CASE WHEN without grouping: every item is in one group.
SELECT pdb_cypher('MATCH (i:AggItem) RETURN CASE WHEN 1 = 1 THEN count(i) ELSE sum(i.price) END AS result');

-- ============================================================================
-- Section 5: DETACH DELETE across edge types
-- ============================================================================

-- Create three nodes joined by edges of three types.
SELECT pdb_cypher('
  CREATE (a:DPerson {name: "Alice"}), (b:DPerson {name: "Bob"}), (c:DPerson {name: "Carol"})
  RETURN a.name AS a, b.name AS b, c.name AS c
');
SELECT pdb_cypher('MATCH (a:DPerson {name: "Alice"}), (b:DPerson {name: "Bob"}) CREATE (a)-[:FRIEND]->(b) RETURN 1 AS ok');
SELECT pdb_cypher('MATCH (a:DPerson {name: "Alice"}), (c:DPerson {name: "Carol"}) CREATE (a)-[:COLLEAGUE]->(c) RETURN 1 AS ok');
SELECT pdb_cypher('MATCH (b:DPerson {name: "Bob"}), (c:DPerson {name: "Carol"}) CREATE (b)-[:MENTOR]->(c) RETURN 1 AS ok');

-- All three edges exist.
SELECT pdb_cypher('MATCH (p:DPerson)-[e]->(q:DPerson) RETURN p.name AS src, type(e) AS rel, q.name AS dst ORDER BY p.name, type(e)');

-- DETACH DELETE Alice removes Alice and her FRIEND and COLLEAGUE edges, but
-- not Bob's MENTOR edge.
SELECT pdb_cypher('MATCH (a:DPerson {name: "Alice"}) DETACH DELETE a RETURN 1 AS ok');

-- Only the MENTOR edge remains.
SELECT pdb_cypher('MATCH (p:DPerson)-[e]->(q:DPerson) RETURN p.name AS src, type(e) AS rel, q.name AS dst');

-- DELETE an edge matched without a type.
SELECT pdb_cypher('MATCH (p:DPerson)-[e]->(q:DPerson) DELETE e RETURN count(e) AS deleted');

-- No edges remain.
SELECT pdb_cypher('MATCH (p:DPerson)-[e]->(q:DPerson) RETURN count(e) AS cnt');

-- Clean up.
SELECT pdb_cypher('MATCH (p:DPerson) DELETE p RETURN count(p) AS deleted');

-- ============================================================================
-- Section 6: edge cases
-- ============================================================================

-- max over no rows returns null.
SELECT pdb_cypher('MATCH (i:AggItem {category: "nonexistent"}) RETURN max(i.name) AS mx');

-- max over a property no node has returns null.
SELECT pdb_cypher('MATCH (i:AggItem) RETURN max(i.nonexistent_prop) AS mx');

-- collect alongside other aggregates returns the same values as alone.
-- WITH ... ORDER BY i.name before the RETURN fixes collect()'s array order:
-- collect keeps its input order, and unordered input varies between runs.
SELECT pdb_cypher('MATCH (i:AggItem) WITH i ORDER BY i.name RETURN i.category AS cat, collect(i.name) AS names, sum(i.price) AS total ORDER BY i.category');

-- An aggregate after a WITH alias returns the alias column, not null: an
-- aggregate's output slot must not collide with the group key's
-- variable-table slot.  exec_aggregate lays out each output row in two
-- parts (variable-table slots in [0, var_count), output slots in
-- [var_count, var_count + total_cols)) so neither write clobbers the
-- other.
SELECT pdb_cypher('CREATE (:AggT {grp: "x", v: 1}), (:AggT {grp: "x", v: 2}), (:AggT {grp: "y", v: 3})');
SELECT pdb_cypher('MATCH (n:AggT) WITH n.grp AS g RETURN g, count(*) AS cnt ORDER BY g');
SELECT pdb_cypher('MATCH (n:AggT) WITH n.v > 1 AS big RETURN big, count(*) AS cnt ORDER BY big');
SELECT pdb_cypher('MATCH (n:AggT) WITH n.grp AS g, n.v AS v RETURN g, count(v) AS cnt, sum(v) AS sm ORDER BY g');
SELECT pdb_cypher('MATCH (n:AggT) DETACH DELETE n');

-- Aggregating with a group key that references the Expand's relationship
-- or end-node variable.  A group key must be evaluated on a row where the
-- Expand has bound those variables; an aggregate pushed below the Expand
-- does not, so the executor aggregates row by row (exec_aggregate) when a
-- group key references either variable anywhere in its expression.
SELECT pdb_cypher('CREATE (a:AggE {n: "a"}), (b:AggE {n: "b"}), (c:AggE {n: "c"})');
SELECT pdb_cypher('MATCH (a:AggE {n:"a"}), (b:AggE {n:"b"}), (c:AggE {n:"c"}) CREATE (a)-[:R]->(b), (a)-[:R]->(c), (b)-[:R]->(c), (a)-[:LIKES]->(c)');
SELECT pdb_cypher('MATCH (a:AggE)-[r:R|LIKES]->(b) RETURN type(r) AS t, count(*) AS c ORDER BY t');
SELECT pdb_cypher('MATCH (a:AggE)-[r]->(b:AggE) RETURN b.n AS dst, count(*) AS c ORDER BY dst');
SELECT pdb_cypher('MATCH (n:AggE) DETACH DELETE n');

-- ============================================================================
-- An aggregate alias that rebinds a variable in scope.  Each column answers
-- its own expression: the alias's variable slot is not another column's.
-- ============================================================================

SELECT pdb_cypher('UNWIND [1.5, 2.5] AS x RETURN avg(x) AS c0, collect(x) AS x');
SELECT pdb_cypher('UNWIND [10, 20] AS x MATCH (i:AggItem) WHERE i.price = x RETURN count(i) AS c0, collect(i.name) AS x');
SELECT pdb_cypher('UNWIND [1.5, 2.5] AS x RETURN collect(x) AS c0, sum(x) AS x');
SELECT pdb_cypher('WITH 10 AS x MATCH (i:AggItem {price: x}) RETURN avg(i.price) AS c0, collect(i.name) AS x');
SELECT pdb_cypher('MATCH (i:AggItem) RETURN count(i) AS c0, min(i.name) AS i');
SELECT pdb_cypher('MATCH (i:AggItem) RETURN sum(i.price) AS s, max(i.price) AS i');
-- The rebound column is carried on by WITH, filtered, and ordered by.
SELECT pdb_cypher('UNWIND [1.5, 2.5] AS x WITH avg(x) AS c0, collect(x) AS x WHERE c0 > 1 RETURN c0, size(x) AS n');
SELECT pdb_cypher('UNWIND [1.5, 2.5] AS x RETURN avg(x) AS c0, count(*) AS x ORDER BY x');
-- With a grouping key, and with a grouping key that rebinds the variable.
SELECT pdb_cypher('UNWIND [1, 1, 2] AS x RETURN x % 2 AS k, sum(x) AS s, collect(x) AS x ORDER BY k');
SELECT pdb_cypher('UNWIND [1, 1, 2] AS x RETURN x % 2 AS x, count(*) AS c ORDER BY x');
SELECT pdb_cypher('UNWIND [1, 3, 2] AS x WITH x, x * 10 AS y RETURN x % 2 AS x, sum(y) AS y ORDER BY x');
-- Inside a correlated subquery, and with DISTINCT.
SELECT pdb_cypher('MATCH (i:AggItem {category: "fruit"}) CALL { WITH i UNWIND [i.price, 1] AS x RETURN avg(x) AS c0, collect(x) AS x } RETURN i.name AS n, c0, x ORDER BY n');
SELECT pdb_cypher('UNWIND [1, 1, 2] AS x RETURN count(DISTINCT x) AS c0, collect(DISTINCT x) AS x');
-- Without aggregation the projection is unchanged.
SELECT pdb_cypher('UNWIND [1.5, 2.5] AS x RETURN x * 2 AS c0, x + 1 AS x');

-- Clean up the test data.
SELECT pdb_cypher('MATCH (i:AggItem) DELETE i RETURN count(i) AS deleted');
