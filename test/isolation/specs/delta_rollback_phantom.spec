# Isolation test: a ROLLBACK must not leave an edge in the graph
#
# delta_append() runs in triggers, at TRIGGER-FIRE time inside the writing
# transaction.  An entry it wrote straight into the shared-memory slot would
# have no abort path: nothing removes it when that transaction rolls back,
# and the store's BFS would reach the rolled-back edge's endpoint while
# pdb_edges holds no such row.
#
# Entries are staged instead: they accumulate in backend-local memory and
# move to the shared slot at PRE_COMMIT, so an abort discards them.  s1
# probes the reach before and after s2 inserts an edge and rolls back; the
# two reaches are equal.
#
# The delta is part of what every snapshot reads until the next build, so a
# rolled-back entry published there would be a wrong answer for every
# reader, given silently.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_id BETWEEN 922000 AND 922099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922000 AND 922099;

    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoDeltaRb', ARRAY['IsoDeltaRb']
    FROM generate_series(922001, 922005) i;
}
setup
{
    -- Its own transaction: a build takes in committed writes only, and the
    -- nodes are store rows.
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}
setup
{
    -- The edges stay delta rows, as they were when written beside the build.
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 922000 + i, 922001, 922001 + i, 'iso_delta_rb'
    FROM generate_series(1, 4) i;
}

teardown
{
    -- The deletes commit before the build, which takes in committed writes
    -- only.
    BEGIN;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 922000 AND 922099;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 922000 AND 922099;
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session s1
step s1_baseline {
    SELECT array_length(pdb_graph_store_bfs(922001, 1), 1) AS reach;
}
# Same probe after s2's rollback. Correct behaviour is the SAME number: an
# aborted transaction changed nothing.
step s1_after {
    SELECT array_length(pdb_graph_store_bfs(922001, 1), 1) AS reach;
}
# pdb_edges must never return the rolled-back edge, whichever way the reach
# probe goes: a nonzero count means the rollback left the row itself, not
# only an entry the BFS reads.
step s1_heap {
    SELECT count(*) AS rolled_back_edge_in_heap
    FROM pdb_edges WHERE edge_id = 922050;
}

session s2
step s2_begin  { BEGIN; }
step s2_insert {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (922050, 'IsoDeltaRb', ARRAY['IsoDeltaRb']);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (922050, 922001, 922050, 'iso_delta_rb');
}
step s2_rollback { ROLLBACK; }

permutation s1_baseline s2_begin s2_insert s2_rollback s1_after s1_heap

# The same probe while s2's insert is still open: the staged entry is in
# s2's backend only, so s1 reaches as far as before, and as far again
# once s2 rolls back.
permutation s1_baseline s2_begin s2_insert s1_after s2_rollback s1_after s1_heap
