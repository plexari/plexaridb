# Isolation test: a TRUNCATE during another session's build leaves nothing behind
#
# TRUNCATE pdb_nodes empties the store: it clears the delta, rolls the
# journal, unlinks the base and builds an empty base at the roll point.
# That build is skipped while another session holds the build lock, and
# the other session's build then runs with no base on disk.  A build reads
# the journal from its base's own position; with no base, from the start of
# the journal -- every truncated change would come back.  The TRUNCATE
# records the roll point as the store's floor, which a store without a base
# reads from, so the truncated graph stays empty.
#
# The other build holds the build lock while it waits on the node-epoch
# table, which a third session holds; the TRUNCATE waits on the same table
# after it has unlinked the base.  When the third session lets go, the first
# build runs with no base and the TRUNCATE's own build finds the lock taken.
#
# A build that finds the lock taken returns false, and says so: false alone
# reads like an empty graph.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926300 AND 926399
                             OR to_node BETWEEN 926300 AND 926399;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926300 AND 926399;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoTruncFloor', ARRAY['IsoTruncFloor'] FROM generate_series(926301, 926303) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (926301, 926302, 'ISO_TRUNC_FLOOR');
}
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}
# A change after the base: it lives only in the delta and the journal.
setup
{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (926304, 'IsoTruncFloor', ARRAY['IsoTruncFloor']);
}

teardown
{
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}

session locker
step lock_epoch   { BEGIN; LOCK TABLE pdb_store_node_epoch IN ACCESS EXCLUSIVE MODE; }
step unlock_epoch { COMMIT; }

session builder
step build_in_flight { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }

# truncate_seen is the truncating session's own next statement.  A session
# runs one step at a time, so it starts only once the TRUNCATE has returned
# (and the other build, which the permutation reports first).  Without it
# the reader's step could start while both were still running, and the
# order of the reports would depend on timing.
session truncater
step truncate { TRUNCATE pdb_nodes; }
step truncate_seen { SELECT count(*) AS nodes_left FROM pdb_nodes WHERE node_id BETWEEN 926300 AND 926399; }

session reader
step read  { SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 926300 AND 926399) AS nodes,
                    (SELECT count(*) FROM pdb_edges_topology WHERE from_node BETWEEN 926300 AND 926399) AS edges; }
step build { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }
step build_skipped { SELECT pdb_graph_store_build() AS built_while_another_builds; }

permutation lock_epoch build_in_flight build_skipped truncate(build_in_flight) unlock_epoch truncate_seen read build read
