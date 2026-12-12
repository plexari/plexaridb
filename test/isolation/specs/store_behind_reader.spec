# Isolation test: a reader behind a newer base sees a writer that commits between its statements
#
# A transaction reads the store base it began with until it ends.  When
# another session's build publishes a newer base, the transaction's
# reader is behind it, and reads the changes since its own base from the
# journal.  A writer publishes its entries at PRE_COMMIT, and at
# PRE_PREPARE for a two-phase transaction, before it commits.  The reader
# keeps the index it built for the next statement while the buffer's count
# stands still, so it collects a writer's entries while the writer is
# still in progress, as the buffer holds them, and each statement's
# snapshot judges them.  Collecting only committed entries would leave a
# writer that commits between two statements of a READ COMMITTED
# transaction missing from every later statement.
#
# Also kept here: a build inside a pinned transaction after another
# session's build builds and reads correctly under READ COMMITTED and
# refuses under REPEATABLE READ (the transaction cannot read the newer
# base, nor its own build of it).
#
# A reader behind keeps its journal index and extends it by what the
# journal gained, rather than rebuilding it at every statement, which would
# read the whole journal since its base each time.  A permutation below
# counts the index builds and extensions across two commits.
#
# A reader whose index came from the shared buffer keeps it too when a
# build moves the buffer on to a newer base: the index holds the journal up
# to the end it recorded with its last copy, and goes on from there.  The
# last permutation reads a node and a relationship from the buffer, then
# both again after another session's writes and build, and counts no build.
#
# Needs max_prepared_transactions > 0 on the server.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 92660000 AND 92669999;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926600 AND 926699;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoBehindReader', ARRAY['IsoBehindReader'] FROM generate_series(926601, 926603) i;
}
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_id BETWEEN 92660000 AND 92669999;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926600 AND 926699;
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}

session reader
step r_begin_rc { BEGIN ISOLATION LEVEL READ COMMITTED; }
step r_begin_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step r_read     { SELECT count(*) AS nodes FROM pdb_nodes
                  WHERE node_id IN (926601, 926602, 926603, 926604, 926605, 926606, 926607); }
step r_edges    { SELECT count(*) AS from_1 FROM pdb_edges WHERE from_node = 926601;
                  SELECT count(*) AS by_id FROM pdb_edges WHERE edge_id IN (92660001, 92660002); }
step r_mark     { SELECT set_config('iso.behind_builds', pdb_delta_index_builds()::text, false) IS NOT NULL
                     AND set_config('iso.behind_extends', pdb_delta_index_extends()::text, false) IS NOT NULL AS marked; }
step r_counts   { SELECT pdb_delta_index_builds() - current_setting('iso.behind_builds')::bigint AS builds_since,
                         pdb_delta_index_extends() - current_setting('iso.behind_extends')::bigint >= 2 AS extended; }
step r_build    { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }
step r_commit   { COMMIT; }

session builder
step b_insert   { INSERT INTO pdb_nodes (node_id, node_type, node_labels)
                  VALUES (926605, 'IsoBehindReader', ARRAY['IsoBehindReader']); }
step b_insert2  { INSERT INTO pdb_nodes (node_id, node_type, node_labels)
                  VALUES (926606, 'IsoBehindReader', ARRAY['IsoBehindReader']); }
step b_insert3  { INSERT INTO pdb_nodes (node_id, node_type, node_labels)
                  VALUES (926607, 'IsoBehindReader', ARRAY['IsoBehindReader']); }
step b_edge1    { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
                  VALUES (92660001, 926601, 926602, 'iso_behind_reader'); }
step b_edge2    { INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
                  VALUES (92660002, 926601, 926603, 'iso_behind_reader'); }
step b_build    { SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt; }

session writer
step w_begin    { BEGIN; }
step w_insert   { INSERT INTO pdb_nodes (node_id, node_type, node_labels)
                  VALUES (926604, 'IsoBehindReader', ARRAY['IsoBehindReader']); }
step w_prepare  { PREPARE TRANSACTION 'iso_behind_reader'; }
step w_commit_prepared   { COMMIT PREPARED 'iso_behind_reader'; }
step w_rollback_prepared { ROLLBACK PREPARED 'iso_behind_reader'; }

# Behind, beside a prepared writer: 3, 3 (not yet committed), then 4 once
# it commits -- READ COMMITTED's next statement sees it.
permutation r_begin_rc r_read b_build w_begin w_insert w_prepare r_read w_commit_prepared r_read r_commit
# The writer rolls back instead: 3 throughout.
permutation r_begin_rc r_read b_build w_begin w_insert w_prepare r_read w_rollback_prepared r_read r_commit
# REPEATABLE READ: 3 throughout, the committed writer included.
permutation r_begin_rr r_read b_build w_begin w_insert w_prepare r_read w_commit_prepared r_read r_commit
# A build inside the pinned transaction after another session's: READ
# COMMITTED builds, then reads the other session's node (4); REPEATABLE
# READ refuses its build.
permutation r_begin_rc r_read b_insert b_build r_build r_read r_commit
permutation r_begin_rr r_read b_insert b_build r_build r_read r_commit
# Behind, across two commits: 3, then 4 and 5, the index built for none of
# them and extended for each.
permutation r_begin_rc r_read b_build r_read r_mark b_insert r_read b_insert2 r_read r_counts r_commit
# An index from the buffer, then behind: 4 nodes and 1 relationship, then 5
# and 2 after the build that folded them, then 6; no build, two extensions.
permutation r_begin_rc b_insert b_edge1 r_read r_edges r_mark b_insert2 b_edge2 b_build r_read r_edges b_insert3 r_read r_counts r_commit
