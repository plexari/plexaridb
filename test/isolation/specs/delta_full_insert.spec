# Isolation test: a write lands while the delta buffer is full and dropping,
# a reader keeps answering from the journal, and the build takes it all in.
#
# At plexaridb.delta_capacity entries the buffer marks the store stale and
# counts every further entry as dropped; the journal holds them, and a reader's view
# index is built from the journal instead.  The case covered is an edge
# INSERT from a node written in the same transaction, committed once the
# buffer is full, beside other writers and readers.  The steps here run one
# at a time, so they hold the states that case passes through, not a race
# between them: the buffer filled past capacity by one session's real
# inserts, an edge INSERT from a new node committed by another while the
# store is stale, a reader answering the committed rows from the journal,
# and the build taking every write into the new base.
#
# isolation-interleave: none -- as said above, the steps hold the states the
# case passes through one at a time; the write's own transaction is opened
# and committed inside s2_write.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    -- Delete by endpoint rather than type, so an edge whose row carries no
    -- type is removed too.
    DELETE FROM pdb_edges WHERE from_node BETWEEN 922300 AND 922399
                             OR to_node BETWEEN 922300 AND 922399;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoDeltaFull';

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoDeltaFull', ARRAY['IsoDeltaFull']
    FROM generate_series(922301, 922303) i;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (922301, 922301, 922302, 'iso_delta_full');
}
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 922300 AND 922399
                             OR to_node BETWEEN 922300 AND 922399;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoDeltaFull';
    COMMIT;
    -- The build's result reports whether nodes remain in the database, which
    -- depends on what else the run holds; only that it ran is this spec's.
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
# Fill past capacity with real edges: an edge is two entries (one a
# direction), so capacity / 2 + 100 edges overflow the buffer at commit
# (plexaridb.delta_capacity, the server's).
step s1_fill {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 9223000000 + g, 922301, 922303, 'iso_delta_full'
    FROM generate_series(1, current_setting('plexaridb.delta_capacity')::int / 2 + 100) g;
}
step s1_stale {
    SELECT pdb_graph_store_info() LIKE '%stale=YES%' AS stale,
           pdb_graph_store_info() LIKE '%dropped=0%' AS none_dropped;
}
# A reader answers every committed edge from the journal-backed view (the
# degree cap lifted: the filled node has every fill edge and one more).
step s1_read {
    SET plexaridb.cypher_supernode_degree_cap = 0;
    SELECT (SELECT count(*)
              FROM pdb_cypher('MATCH (a:IsoDeltaFull)-[:iso_delta_full]->(b) WHERE id(a) = 922301 RETURN b') r)
         = current_setting('plexaridb.delta_capacity')::int / 2 + 101 AS every_edge_from_a;
    SELECT count(*) AS edges_from_new_node
    FROM pdb_cypher('MATCH (a:IsoDeltaFull)-[:iso_delta_full]->(b) WHERE id(a) = 922350 RETURN b') r;
}
step s1_build { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }
step s1_after {
    SELECT pdb_graph_store_info() LIKE '%stale=no%' AS fresh;
    SELECT count(*) AS edges_from_new_node FROM pdb_edges WHERE from_node = 922350;
    SELECT pdb_graph_store_bfs(922350, 1) AS reach_from_new_node;
}

session s2
# The shape under test: a node written in this transaction, and edges from
# it, committed while the buffer is full and dropping.
step s2_write {
    BEGIN;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (922350, 'IsoDeltaFull', ARRAY['IsoDeltaFull'],
            jsonb_build_object('id', 922350));
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (922351, 922350, 922302, 'iso_delta_full'),
           (922352, 922350, 922303, 'iso_delta_full');
    COMMIT;
    SELECT pdb_graph_store_info() LIKE '%stale=YES%' AS still_stale;
}

permutation s1_fill s1_stale s2_write s1_read s1_build s1_after
