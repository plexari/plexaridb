# Isolation test: a build never folds a write whose transaction has not committed
#
# A writer publishes its entries to the shared delta and the journal at
# PRE_COMMIT, and at PRE_PREPARE for a two-phase transaction -- before it
# commits.  A build that folded every published entry would put a
# prepared transaction's write into the base, where every snapshot would
# see it before it committed, and keep it there if the transaction rolled
# back: a rolled-back node would stay, a rolled-back update keep its value,
# a rolled-back delete keep the node gone.  So the build folds only the
# entries of writers below the fold horizon, and of those only the
# committed ones; a prepared transaction holds the horizon at its xid
# until it resolves.
#
# Needs max_prepared_transactions > 0 on the server.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926200 AND 926299
                             OR to_node BETWEEN 926200 AND 926299;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926200 AND 926299;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT i, 'IsoFoldPrepared', ARRAY['IsoFoldPrepared'], jsonb_build_object('v', 1)
    FROM unnest(ARRAY[926201, 926202, 926203, 926209]) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (926201, 926202, 'ISO_FOLD_PREPARED'), (926202, 926203, 'ISO_FOLD_PREPARED');
}
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926200 AND 926299
                             OR to_node BETWEEN 926200 AND 926299;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926200 AND 926299;
    COMMIT;
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}

session writer
step begin      { BEGIN; }
step ins_node   { INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
                  VALUES (926204, 'IsoFoldPrepared', ARRAY['IsoFoldPrepared'], jsonb_build_object('v', 1)); }
# A node with no relationships, so the fold's cases stay about nodes.
step del_node   { DELETE FROM pdb_nodes WHERE node_id = 926209; }
step upd_node   { UPDATE pdb_nodes SET properties = jsonb_build_object('v', 10) WHERE node_id = 926201; }
step prepare    { PREPARE TRANSACTION 'iso_fold_prepared'; }
step rollback_prepared { ROLLBACK PREPARED 'iso_fold_prepared'; }
step commit_prepared   { COMMIT PREPARED 'iso_fold_prepared'; }

session other
step build      { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }
step read       { SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 926200 AND 926299) AS nodes,
                         (SELECT sum((properties->>'v')::int) FROM pdb_nodes WHERE node_id BETWEEN 926200 AND 926299) AS v_sum,
                         (SELECT count(*) FROM pdb_edges_topology WHERE from_node BETWEEN 926200 AND 926299) AS edges; }
# The node epoch: a prepared writer records itself at PRE_PREPARE, and its
# row is visible once COMMIT PREPARED makes the writer so.  A build while
# it is prepared holds its node back and stamps the epoch stale; the build
# after it commits stamps the epoch current.
step epoch      { SELECT live - built AS writers_since_build, live = built AS current
                    FROM pdb_store_node_epoch; }

# An update built while prepared: not visible, and not after the rollback.
permutation begin upd_node prepare build read rollback_prepared read build read
# The same update committed: visible once it commits, and kept by the next build.
permutation begin upd_node prepare build read commit_prepared read build read
# A rolled-back insert and delete, built after the rollback: neither left a trace.
permutation begin ins_node prepare rollback_prepared build read
permutation begin del_node prepare rollback_prepared build read
# A node insert prepared, built, committed, built again: the epoch stays
# stale until the build after the commit, which stamps it current.
permutation begin ins_node prepare build epoch commit_prepared epoch build epoch read
