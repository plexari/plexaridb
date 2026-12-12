# Isolation test: a graph snapshot (pdb_create_snapshot copies every node
# and edge into the pdb_snapshot_* tables) holds what the calling
# transaction's snapshot sees, while another session writes nodes or
# takes a graph snapshot of the same name.  Ten IsoSnap nodes exist at the
# start; the writer adds an eleventh.
#
#   - A REPEATABLE READ transaction that began before the other session
#     committed the new node copies 10 nodes; the live table holds 11.
#   - An uncommitted node is not copied by another session's snapshot.
#   - Two snapshots of one name: the second waits on the first's
#     uncommitted row (the name is unique), then fails if the first
#     commits and succeeds if it rolls back.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    DELETE FROM pdb_edges WHERE edge_type = 'SNAP_LINK';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoSnap';
    -- Snapshot rows by name; their node and edge copies cascade.
    DELETE FROM pdb_graph_snapshots WHERE snapshot_name = 'iso_snap_test';

    INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
    SELECT 4200 + i, 'IsoSnap',
           jsonb_build_object('name', 'snap_' || i), ARRAY['IsoSnap']
    FROM generate_series(1, 10) i
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = 4200 + i);
}

teardown
{
    DELETE FROM pdb_graph_snapshots WHERE snapshot_name = 'iso_snap_test';
    DELETE FROM pdb_edges WHERE edge_type = 'SNAP_LINK';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoSnap';
}

session s1
step s1_begin { BEGIN; }
step s1_rr {
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    SELECT count(*) AS cnt FROM pdb_nodes WHERE node_type = 'IsoSnap';
}
step s1_create_snap {
    SELECT (pdb_create_snapshot('iso_snap_test') ->> 'nodes')::bigint > 0 AS snap_created;
}
step s1_commit { COMMIT; }
step s1_rollback { ROLLBACK; }
step s1_snap_nodes {
    SELECT count(*) AS snap_nodes
    FROM pdb_snapshot_nodes sn
    JOIN pdb_graph_snapshots g ON g.id = sn.snapshot_id
    WHERE g.snapshot_name = 'iso_snap_test' AND sn.node_type = 'IsoSnap';
}

session s2
step s2_begin { BEGIN; }
step s2_add_node {
    INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
    VALUES (4250, 'IsoSnap', jsonb_build_object('name', 'snap_extra'), ARRAY['IsoSnap']);
}
step s2_create_snap {
    SELECT (pdb_create_snapshot('iso_snap_test') ->> 'nodes')::bigint > 0 AS snap_created;
}
step s2_commit { COMMIT; }
step s2_count {
    SELECT count(*) AS cnt FROM pdb_nodes WHERE node_type = 'IsoSnap';
}

# The graph snapshot copies what the REPEATABLE READ snapshot sees, not
# the node the other session committed after it.
permutation s1_rr s2_add_node s1_create_snap s1_commit s1_snap_nodes s2_count

# An uncommitted node is not copied.
permutation s2_begin s2_add_node s1_create_snap s2_commit s1_snap_nodes s2_count

# A second snapshot of one name waits, then fails on the committed name.
permutation s1_begin s1_create_snap s2_create_snap s1_commit s1_snap_nodes

# ... and succeeds when the first rolls back.
permutation s1_begin s1_create_snap s2_create_snap s1_rollback s1_snap_nodes
