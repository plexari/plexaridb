# Isolation test: a snapshot taken before another session's store rebuild
#
# A base's rows pass every snapshot, so a build may fold into it only the
# changes every snapshot sees alike: those whose writers are below the fold
# horizon, the oldest transaction any snapshot in the database may still
# treat as running.  Here a reader takes its snapshot and reads the graph
# only after another session has written, committed and rebuilt.  Folded
# without the horizon, the new base hands that reader the write: an inserted
# node or relationship appears, a deleted node and its relationships vanish,
# an updated property shows its new value.  Held back by the horizon, the
# write stays in the delta and the reader's snapshot judges it.
#
# Each way a snapshot can predate the base its first graph read maps:
#   - REPEATABLE READ, the transaction's first graph read after the rebuild;
#   - READ COMMITTED, a cursor declared before and fetched after;
#   - READ COMMITTED, one statement whose snapshot is taken before and whose
#     scan runs after (it waits on an advisory lock the writer holds);
#   - a REPEATABLE READ transaction that runs the build itself, which maps
#     its own new base;
#   - a bulk loader's staged node (pdb_nodes_staging), which the build takes
#     in whole.
# Every read inside the snapshot answers (3 nodes, v_sum 3, 2 relationships);
# the read after it ends sees the write.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926100 AND 926199
                             OR to_node BETWEEN 926100 AND 926199;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926100 AND 926199;
    DELETE FROM pdb_nodes_staging WHERE node_id BETWEEN 926100 AND 926199;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT i, 'IsoRebuildSnap', ARRAY['IsoRebuildSnap'], jsonb_build_object('v', 1)
    FROM generate_series(926101, 926103) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (926101, 926102, 'ISO_REBUILD_SNAP'), (926102, 926103, 'ISO_REBUILD_SNAP');
}
# The build runs in its own transaction, so it takes in the committed
# setup rows.
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926100 AND 926199
                             OR to_node BETWEEN 926100 AND 926199;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926100 AND 926199;
    DELETE FROM pdb_nodes_staging WHERE node_id BETWEEN 926100 AND 926199;
    COMMIT;
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}

session reader
step rr_begin   { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS snapshot_taken; }
step rr_pin     { BEGIN ISOLATION LEVEL REPEATABLE READ;
                  SELECT count(*) AS edges FROM pdb_edges_topology
                   WHERE from_node BETWEEN 926100 AND 926199; }
step read       { SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 926100 AND 926199) AS nodes,
                         (SELECT sum((properties->>'v')::int) FROM pdb_nodes WHERE node_id BETWEEN 926100 AND 926199) AS v_sum,
                         (SELECT count(*) FROM pdb_edges_topology WHERE from_node BETWEEN 926100 AND 926199) AS edges; }
step own_build  { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }
step rc_declare { BEGIN;
                  DECLARE c CURSOR FOR
                  SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 926100 AND 926199) AS nodes,
                         (SELECT sum((properties->>'v')::int) FROM pdb_nodes WHERE node_id BETWEEN 926100 AND 926199) AS v_sum,
                         (SELECT count(*) FROM pdb_edges_topology WHERE from_node BETWEEN 926100 AND 926199) AS edges; }
step rc_fetch   { FETCH ALL FROM c; }
step commit     { COMMIT; }

# A READ COMMITTED statement whose snapshot is taken before it blocks on the
# writer's advisory lock, and whose graph scans run after the lock is
# released: the one-time filter evaluates the lock before either scan.
session delayed
step delayed_read
{
    WITH w AS MATERIALIZED (SELECT 1 AS x FROM pg_advisory_lock(926100))
    SELECT (SELECT count(*) FROM pdb_nodes
             WHERE node_id BETWEEN 926100 AND 926199 AND (SELECT x FROM w) = 1) AS nodes,
           (SELECT sum((properties->>'v')::int) FROM pdb_nodes
             WHERE node_id BETWEEN 926100 AND 926199 AND (SELECT x FROM w) = 1) AS v_sum,
           (SELECT count(*) FROM pdb_edges_topology
             WHERE from_node BETWEEN 926100 AND 926199 AND (SELECT x FROM w) = 1) AS edges;
}
step delayed_unlock { SELECT pg_advisory_unlock(926100) AS unlocked; }

session writer
step lock       { SELECT pg_advisory_lock(926100) IS NOT NULL AS locked; }
step unlock     { SELECT pg_advisory_unlock(926100) AS unlocked; }
step ins_node   { INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
                  VALUES (926104, 'IsoRebuildSnap', ARRAY['IsoRebuildSnap'], jsonb_build_object('v', 1)); }
step del_node   { DELETE FROM pdb_edges WHERE from_node = 926103 OR to_node = 926103;
                  DELETE FROM pdb_nodes WHERE node_id = 926103; }
step upd_node   { UPDATE pdb_nodes SET properties = jsonb_build_object('v', 10) WHERE node_id = 926101; }
step ins_edge   { INSERT INTO pdb_edges (from_node, to_node, edge_type)
                  VALUES (926103, 926101, 'ISO_REBUILD_SNAP'); }
# A bulk loader's staged node: it reaches queries only through the build
# that takes it in, which must wait while a snapshot older than the load
# remains.
step stage_node { INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels, properties)
                  VALUES (926105, 'IsoRebuildSnap', ARRAY['IsoRebuildSnap'], jsonb_build_object('v', 1)); }
step build      { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }

# REPEATABLE READ: the snapshot is taken, the graph is read only after the
# write and the rebuild.
permutation rr_begin ins_node build read commit read
permutation rr_begin del_node build read commit read
permutation rr_begin upd_node build read commit read
permutation rr_begin ins_edge build read commit read

# READ COMMITTED: a cursor declared before the write and the rebuild.
permutation rc_declare ins_node build rc_fetch commit read
permutation rc_declare del_node build rc_fetch commit read
permutation rc_declare upd_node build rc_fetch commit read

# READ COMMITTED: one statement, its snapshot before, its scans after.
permutation lock delayed_read ins_node build unlock delayed_unlock read
permutation lock delayed_read del_node build unlock delayed_unlock read
permutation lock delayed_read upd_node build unlock delayed_unlock read

# A pinned REPEATABLE READ transaction that runs the build itself.
permutation rr_pin ins_edge own_build read commit read

# A staged load built while a snapshot older than it is open: the build
# leaves the staging for later; the build after the snapshot ends takes it.
permutation rr_begin stage_node build read commit build read
