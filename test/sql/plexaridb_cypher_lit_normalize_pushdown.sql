-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- Literal normalization keeps predicate pushdown.
--
-- With plexaridb.cypher_lit_normalize on (the default), the planner
-- replaces literal property values with parameters before it computes
-- the plan cache key, so statements that differ only in a literal share
-- one cache entry.  The code that writes SQL resolves each such parameter
-- to the call's literal value when it builds the SQL, so a normalized
-- predicate is still pushed down into the SQL.
--
-- This test checks that the EXPLAIN output still carries the [pushdown]
-- marker for the shapes normalization rewrites (WHERE n.prop = literal,
-- an OR of equalities, a range on _id).  plexaridb_cypher_lit_normalize.sql
-- checks the rows normalization returns; this file checks the plans.

SET client_min_messages = warning;
CREATE EXTENSION IF NOT EXISTS plexaridb;
RESET client_min_messages;

-- Normalization is on by default; the test sets it explicitly anyway.
SET plexaridb.cypher_lit_normalize = on;

-- ====================================================================
-- Setup
-- ====================================================================
SELECT pdb_cypher('MATCH (n:M32T) DETACH DELETE n RETURN count(*)');
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT 8000000 + i, 'M32T', ARRAY['M32T'],
       jsonb_build_object('id', i, 'name', 'p' || i,
                          'city', CASE i % 3 WHEN 0 THEN 'NYC'
                                              WHEN 1 THEN 'LA'
                                              ELSE 'SF' END)
FROM generate_series(1, 10) AS i;

-- ====================================================================
-- 1. Equality pushdown survives normalization.
--    Normalization rewrites `n.name = 'p1'` to `n.name = $_pdb_lit_0`,
--    and the plan still pushes the comparison down.
-- ====================================================================
SELECT (pdb_cypher_explain('MATCH (n:M32T) WHERE n.name = ''p1'' RETURN n.name')
        ~ '\[pushdown\]') AS eq_pushdown_present;

-- ====================================================================
-- 2. A range on _id is pushed down; _id maps to the node_id column.
-- ====================================================================
SELECT (pdb_cypher_explain('MATCH (n:M32T) WHERE n._id >= 8000005 RETURN n.name')
        ~ '\[pushdown\]') AS id_range_pushdown_present;

-- ====================================================================
-- 3. An OR of two normalized equalities is pushed down.
-- ====================================================================
SELECT (pdb_cypher_explain('MATCH (n:M32T) WHERE n.city = ''NYC'' OR n.city = ''LA'' RETURN n.name')
        ~ '\[pushdown\]') AS or_pushdown_present;

-- ====================================================================
-- 4. A pushed-down equality leaves no Filter in the plan.
-- ====================================================================
SELECT (pdb_cypher_explain('MATCH (n:M32T) WHERE n.name = ''p3'' RETURN n.name')
        ~ 'Filter') AS filter_present_after_eq_pushdown;

-- ====================================================================
-- 5. An equality in the pattern's property map is matched inside the
--    node scan, which EXPLAIN marks `{props}` rather than `[pushdown]`.
--    The check confirms that the normalized pattern map still takes
--    that form.
-- ====================================================================
SELECT (pdb_cypher_explain('MATCH (n:M32T {name: ''p4''}) RETURN n.name')
        ~ '\{props\}') AS pattern_inline_props_present;

-- ====================================================================
-- 6. The pushed-down predicate returns the right rows.  The two
--    statements differ only in the literal, so the second reuses the
--    first's cache entry and its SQL must take the second literal.
-- ====================================================================
SELECT pdb_cypher_cache_clear();
SELECT pdb_cypher('MATCH (n:M32T) WHERE n.name = ''p2'' RETURN n.name AS name');
SELECT pdb_cypher('MATCH (n:M32T) WHERE n.name = ''p7'' RETURN n.name AS name');
-- Each call returns its own row: the parameter resolves to p2, then p7.

-- ====================================================================
-- Cleanup
-- ====================================================================
DELETE FROM pdb_nodes WHERE node_labels && ARRAY['M32T'];
RESET plexaridb.cypher_lit_normalize;
