-- Copyright (c) The PlexariDB Authors
--
-- This file is part of PlexariDB and is licensed under
-- the Apache License 2.0. See LICENSE and NOTICE in the repository root.
--
-- SPDX-License-Identifier: Apache-2.0

-- ============================================================================
-- Scope-GC safety
--
-- pdb_edge_scope records the INTERSECTION OF ENDPOINT MEMBERSHIPS -- it
-- answers "which graphs can see this edge".  The ABSENCE of that row does
-- not mean "this edge is garbage": an edge outside every graph's scope
-- can still be a live row its owner wants kept.
--
-- Three rules follow, and this file pins them:
--   1. The sweep, pdb_scope_gc(), REPORTS such rows and deletes nothing.
--   2. _pdb_edge_scope_maintain() does not honour the user-settable
--      setting plexaridb.bulk_edge_insert, so a bulk insert cannot leave
--      an edge with no scope row.
--   3. The collection primitives, pdb_scope_gc_edge() and
--      pdb_scope_gc_node(), collect only a row the transaction's own delete
--      has just taken out of a graph: called directly on any other row, they
--      refuse.  A delete still collects the row it took out of its last
--      graph (the last section).
--
-- The file also proves the sweep still works: a change that turned the
-- garbage collector (GC) into a no-op would pass every survival
-- assertion, so every survival case below is paired with an assertion
-- that the sweep still REPORTS the row it left in place.  A GC that
-- reports nothing fails here.
--
-- Labels W34* and node ids 934xxx belong to this file alone.
-- ============================================================================

CREATE EXTENSION IF NOT EXISTS plexaridb;
SET search_path = plexaridb, public;

SELECT pdb_create_graph('w34g') IS NOT NULL AS graph_made;

-- ---------------------------------------------------------------------------
-- ROUTE 1 -- the one needing no setting and no privilege.
--
-- pdb_remove_node_from_graph() is an ordinary API call.  It strips the
-- edge's scope row while leaving the edge itself alive, which is the
-- state a deleting sweep would take for garbage.  This is the more
-- important of the two routes because nothing unusual is required to
-- reach it.
-- ---------------------------------------------------------------------------
SELECT pdb_create_node_in_graph(934001, 'W34Node', '{"k": 1}', 'w34g') AS n1;
SELECT pdb_create_node_in_graph(934002, 'W34Node', '{"k": 2}', 'w34g') AS n2;
SELECT pdb_create_edge_in_graph(934001, 934002, 'W34MyRel', '{}', 'w34g')
       IS NOT NULL AS user_edge_made;

SELECT count(*) AS r1_scope_rows_before
FROM pdb_edge_scope s JOIN pdb_edges e USING (edge_id)
WHERE e.edge_type = 'W34MyRel';

SELECT pdb_remove_node_from_graph(934001, 'w34g') AS r1_membership_removed;

-- The precondition for the rest of this route: scope row gone, edge alive.
SELECT count(*) AS r1_scope_rows_after_MUST_BE_0
FROM pdb_edge_scope s JOIN pdb_edges e USING (edge_id)
WHERE e.edge_type = 'W34MyRel';

-- Rule 1: the sweep REPORTS it and leaves it alone.  Both halves matter:
-- survival alone would also pass on a GC that did nothing at all.
SELECT edges_collected >= 1 AS r1_sweep_still_reports FROM pdb_scope_gc();
SELECT count(*) AS r1_user_edge_survives FROM pdb_edges WHERE edge_type = 'W34MyRel';

-- Rule 3: the PRIMITIVE, pdb_scope_gc_edge(), refuses the same row.  It
-- collects only a row a delete in this transaction has just taken out of a
-- graph (the delete proves it first); called directly on this edge, which
-- no delete took out, it raises and the edge stays.
SELECT count(*) AS r1_edge_present_before_primitive
FROM pdb_edges WHERE edge_type = 'W34MyRel';

SELECT pdb_scope_gc_edge(
    (SELECT edge_id FROM pdb_edges WHERE edge_type = 'W34MyRel')
) AS r1_primitive_refuses;

SELECT count(*) AS r1_edge_kept_after_primitive
FROM pdb_edges WHERE edge_type = 'W34MyRel';

-- ---------------------------------------------------------------------------
-- ROUTE 2 -- the user-settable plexaridb.bulk_edge_insert, closed at
-- the source by rule 2.
--
-- If the trigger honoured this setting, every edge of a bulk load through
-- it would have NO scope row.  The assertion is on the scope row rather
-- than on survival, because rule 2 says the state is not reachable, not
-- that the GC tolerates it.
-- ---------------------------------------------------------------------------
SELECT pdb_create_node_in_graph(934011, 'W34Node', '{"k": 3}', 'w34g') AS n3;
SELECT pdb_create_node_in_graph(934012, 'W34Node', '{"k": 4}', 'w34g') AS n4;

SET plexaridb.bulk_edge_insert = 'on';
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, graph_id)
VALUES (934100, 934011, 934012, 'W34GucRel',
        (SELECT graph_id FROM pdb_graphs WHERE graph_name = 'w34g'));
RESET plexaridb.bulk_edge_insert;

SELECT count(*) AS r2_scope_row_written_ANYWAY FROM pdb_edge_scope WHERE edge_id = 934100;
SELECT count(*) AS r2_guc_edge_survives FROM pdb_edges WHERE edge_id = 934100;

-- ---------------------------------------------------------------------------
-- THE SWEEP STILL REPORTS.
--
-- Leftover rows made by direct maintenance DML -- the case the sweep
-- exists for -- must be reported.  This is the assertion that fails if
-- the GC is made safe by having it return zeros.
-- ---------------------------------------------------------------------------
SELECT pdb_create_node_in_graph(934021, 'W34Orphan', '{"k": 5}', 'w34g') AS n5;
DELETE FROM pdb_node_graphs WHERE node_id = 934021;

SELECT nodes_collected >= 1 AS gc_reports_the_orphan_node FROM pdb_scope_gc();
SELECT count(*) AS orphan_node_not_deleted FROM pdb_nodes WHERE node_id = 934021;

-- ---------------------------------------------------------------------------
-- LAST-MEMBERSHIP GC IS UNAFFECTED -- deleting a row's last membership
-- still collects it, whatever rules 1 and 3 say.
--
-- Last-membership GC is a DIFFERENT mechanism that shares the name:
-- DETACH DELETE reaches pdb_scope_gc_node/_edge from a caller that has
-- just removed the membership and therefore knows the row is leaving its
-- last graph.  That caller has the ownership fact the sweep lacks, and
-- proves it to the primitive, so it still collects.  If this fails, the
-- primitives refuse a row a delete proved, or rule 1 has reached them.
-- ---------------------------------------------------------------------------
SET plexaridb.current_graph = 'w34g';
SELECT count(*) AS lastm_created FROM pdb_cypher(
    'CREATE (a:W34LastM {k: 1})-[:W34LastR]->(b:W34LastM {k: 2}) RETURN a');
SELECT count(*) AS lastm_nodes_before FROM pdb_nodes WHERE node_type = 'W34LastM';
SELECT count(*) AS lastm_edges_before FROM pdb_edges WHERE edge_type = 'W34LastR';

SELECT count(*) AS lastm_detached FROM pdb_cypher(
    'MATCH (n:W34LastM) DETACH DELETE n RETURN 1 AS one');

SELECT count(*) AS lastm_nodes_after_MUST_BE_0 FROM pdb_nodes WHERE node_type = 'W34LastM';
SELECT count(*) AS lastm_edges_after_MUST_BE_0 FROM pdb_edges WHERE edge_type = 'W34LastR';

-- ---------------------------------------------------------------------------
-- Cleanup.  Scoped to this file's ids: never an unscoped DELETE FROM pdb_nodes.
-- The sweep does not collect, so this file removes its own residue.
-- ---------------------------------------------------------------------------
DELETE FROM pdb_edges WHERE edge_type IN ('W34MyRel', 'W34GucRel');
DELETE FROM pdb_node_graphs WHERE node_id IN (934001, 934002, 934011, 934012, 934021);
DELETE FROM pdb_nodes WHERE node_id IN (934001, 934002, 934011, 934012, 934021);
DELETE FROM pdb_graphs WHERE graph_name = 'w34g';
RESET plexaridb.current_graph;
