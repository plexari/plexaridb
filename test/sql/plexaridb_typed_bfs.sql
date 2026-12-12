-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Breadth-first search (BFS) by edge type: pdb_friends_within and
-- pdb_find_shortest_path read only the entries of one edge type in each
-- node's run, and the shortest-path search runs from both ends and meets in
-- the middle.
--
-- Setup (label V48; node n below is id 9480nn, except big):
--
--     a(1)-b(2)-c(3)-d(4)      V48Knows ("KNOWS" below), undirected in the store
--     a(1)-e(5)-d(4)           a second, shorter route a..d
--     b(2)-e(5)                a cycle
--     d(4)-big(4398046948001)  the neighbor whose id does not fit in int32
--     a -> f(6), g(7), h(8)    V48Other, so a's run also holds another type
--     z(9)                     no KNOWS edge at all (V48Other from a)
--     chain p0(20)..p7(27)     seven KNOWS hops
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
\getenv abs_srcdir PG_ABS_SRCDIR
\set test_store_build_file :abs_srcdir '/include/test_store_build.sql'
\i :test_store_build_file
SET client_min_messages = warning;

DELETE FROM pdb_edges WHERE edge_type IN ('V48Knows', 'V48Other');
DELETE FROM pdb_nodes WHERE node_type = 'V48';

INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
SELECT i, 'V48', ARRAY['V48'], '{}'::jsonb
FROM unnest(ARRAY[948001, 948002, 948003, 948004, 948005, 948006, 948007,
                  948008, 948009, 4398046948001,
                  948020, 948021, 948022, 948023, 948024, 948025, 948026,
                  948027]::bigint[]) AS i;

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
    (948001, 948001, 948002, 'V48Knows'),
    (948002, 948002, 948003, 'V48Knows'),
    (948003, 948003, 948004, 'V48Knows'),
    (948004, 948001, 948005, 'V48Knows'),
    (948005, 948005, 948004, 'V48Knows'),
    (948006, 948002, 948005, 'V48Knows'),
    (948007, 948004, 4398046948001, 'V48Knows'),
    (948008, 948001, 948006, 'V48Other'),
    (948009, 948001, 948007, 'V48Other'),
    (948010, 948001, 948008, 'V48Other'),
    (948011, 948001, 948009, 'V48Other'),
    (948020, 948020, 948021, 'V48Knows'),
    (948021, 948021, 948022, 'V48Knows'),
    (948022, 948022, 948023, 'V48Knows'),
    (948023, 948023, 948024, 'V48Knows'),
    (948024, 948024, 948025, 'V48Knows'),
    (948025, 948025, 948026, 'V48Knows'),
    (948026, 948026, 948027, 'V48Knows');

SELECT public.test_store_build() IS NOT NULL AS built;
RESET client_min_messages;

-- ---------------------------------------------------------------------------
-- Reach by type: the right rows across types, cycles and ids past 2^31.
-- ---------------------------------------------------------------------------
-- Depth 1 from a: b and e only (the V48Other neighbors are not KNOWS).
SELECT array_agg(node_id ORDER BY node_id) AS a_depth1
FROM pdb_friends_within(948001, 1, 'V48Knows');

-- Depth 2 from a: b, e, c, d.  Depth 3 adds big.  Depth 6 is the same.
SELECT array_agg(node_id ORDER BY node_id) AS a_depth2
FROM pdb_friends_within(948001, 2, 'V48Knows');
SELECT array_agg(node_id ORDER BY node_id) AS a_depth3
FROM pdb_friends_within(948001, 3, 'V48Knows');
SELECT count(*) AS a_depth6 FROM pdb_friends_within(948001, 6, 'V48Knows');

-- From the id past 2^31, and from the node with no KNOWS edge.
SELECT array_agg(node_id ORDER BY node_id) AS big_depth2
FROM pdb_friends_within(4398046948001, 2, 'V48Knows');
SELECT count(*) AS z_depth3 FROM pdb_friends_within(948009, 3, 'V48Knows');

-- An unknown type and an unknown start both answer no rows.
SELECT count(*) AS unknown_type FROM pdb_friends_within(948001, 2, 'V48Nope');
SELECT count(*) AS unknown_start FROM pdb_friends_within(948999, 2, 'V48Knows');

-- ---------------------------------------------------------------------------
-- The shortest path, endpoints included, start first.
-- ---------------------------------------------------------------------------
-- a..d has a 3-hop route through b, c and a 2-hop route through e.
SELECT pdb_find_shortest_path(948001::bigint, 948004::bigint, 'V48Knows') AS a_to_d;
SELECT pdb_find_shortest_path(948004::bigint, 948001::bigint, 'V48Knows') AS d_to_a;
-- a..big: 3 hops, the last one to the id past 2^31.
SELECT pdb_find_shortest_path(948001::bigint, 4398046948001::bigint, 'V48Knows') AS a_to_big;
SELECT pdb_find_shortest_path(4398046948001::bigint, 948001::bigint, 'V48Knows') AS big_to_a;
-- Neighbors, and a node to itself.
SELECT pdb_find_shortest_path(948002::bigint, 948005::bigint, 'V48Knows') AS b_to_e;
SELECT pdb_find_shortest_path(948003::bigint, 948003::bigint, 'V48Knows') AS c_to_c;
-- The bound is six hops: p0..p6 is found, p0..p7 is not.
SELECT array_length(pdb_find_shortest_path(948020::bigint, 948026::bigint, 'V48Knows'), 1) AS six_hops_nodes;
SELECT pdb_find_shortest_path(948020::bigint, 948027::bigint, 'V48Knows') IS NULL AS seven_hops_is_null;
-- No route at all (z has no KNOWS edge), and the other type does not count.
SELECT pdb_find_shortest_path(948001::bigint, 948009::bigint, 'V48Knows') IS NULL AS a_to_z_is_null;
SELECT pdb_find_shortest_path(948001::bigint, 948006::bigint, 'V48Knows') IS NULL AS a_to_f_by_knows_is_null;
SELECT pdb_find_shortest_path(948001::bigint, 948006::bigint, 'V48Other') AS a_to_f_by_other;

-- ---------------------------------------------------------------------------
-- A walk by edge type examines that type's entries only.  a's run holds 2
-- KNOWS entries and 4 V48Other entries; a depth-1 walk expands a alone, so
-- the entries counter advances by a's degree in that type, not its whole
-- degree.
-- ---------------------------------------------------------------------------
SELECT pdb_gai_stats_reset();
SELECT count(*) AS a_knows FROM pdb_friends_within(948001, 1, 'V48Knows');
SELECT pdb_csr_scan_entries() AS entries_examined_depth1;
SELECT pdb_gai_stats_reset();
SELECT count(*) AS a_other FROM pdb_friends_within(948001, 1, 'V48Other');
SELECT pdb_csr_scan_entries() AS entries_examined_other;
-- The two-sided search for a..d expands a (2 entries) and d (3 entries: c,
-- e, big) and meets, examining 5; a one-sided search would expand a, b and e
-- and reach d from e's run, examining 2 + 3 + 3 = 8.
SELECT pdb_gai_stats_reset();
SELECT pdb_find_shortest_path(948001::bigint, 948004::bigint, 'V48Knows') IS NOT NULL AS found;
SELECT pdb_csr_scan_entries() AS entries_examined_two_sided;

-- Cleanup
SET client_min_messages = warning;
DELETE FROM pdb_edges WHERE edge_type IN ('V48Knows', 'V48Other');
DELETE FROM pdb_nodes WHERE node_type = 'V48';
RESET client_min_messages;
