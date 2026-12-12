# Isolation test: a build takes in the writes every snapshot of its own
# session sees
#
# A build folds into the base only changes every snapshot that will read
# the base sees.  The building session's own snapshots are asked one by
# one: the active snapshot and the snapshot of every query still running
# -- here the calling statement's, when a function reads the graph and
# then builds.  Session x holds an xid, so it holds that statement
# snapshot's xmin down, but holds no snapshot while idle; it ends while
# t's function waits on an advisory lock, so t's later snapshots are newer
# than the statement's.
#
# Judged by the xmin alone, a session that wrote nodes and then built them
# in a function would hold back every write committed after x began, its
# own earlier writes included, whenever another transaction was running
# anywhere: the build would answer false ("the base holds no node yet")
# and a CSR walk would refuse.  Asked exactly, the calling statement's
# snapshot sees every write committed before the statement began, the
# session's own or another's, and nothing is held.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'SfoW421';
    CREATE OR REPLACE FUNCTION sfo421_read_wait_build() RETURNS text
    LANGUAGE plpgsql AS $f$
    DECLARE
        n bigint;
    BEGIN
        -- The graph is read: the transaction pins its base.
        SELECT count(*) INTO n FROM pdb_nodes WHERE node_type = 'SfoW421';
        PERFORM pg_advisory_lock(4211);
        PERFORM pg_advisory_unlock(4211);
        PERFORM pdb_graph_store_build();
        RETURN regexp_replace(pdb_graph_store_info()::text, '.*(build_fold_held=-?[0-9]+).*', '\1');
    END $f$;
}

setup { DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$; }

teardown
{
    DELETE FROM pdb_nodes WHERE node_type = 'SfoW421';
    DROP FUNCTION IF EXISTS sfo421_read_wait_build();
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session x
step x_begin    { BEGIN; SELECT txid_current() > 0 AS has_xid; }
step x_commit   { COMMIT; }

session w
step w_add      {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9421001, 'SfoW421', ARRAY['SfoW421']);
}

session lk
step lk_hold    { SELECT pg_advisory_lock(4211); }
step lk_free    { SELECT pg_advisory_unlock(4211); }

session t
# The NOTICE a build that holds every change back raises depends on what
# else the shared database's base holds; build_fold_held is what is asserted.
setup           { SET client_min_messages = warning; }
step t_add      {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9421002, 'SfoW421', ARRAY['SfoW421']);
}
step t_rr       { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step t_call     { SELECT sfo421_read_wait_build() AS held; }
step t_commit   { COMMIT; }

# The session's own earlier write: taken in, nothing held.
permutation x_begin t_add lk_hold t_call x_commit lk_free
# Another session's write, committed after x began but before the
# statement: the statement's snapshot sees it, and nothing is held.
permutation x_begin w_add lk_hold t_call x_commit lk_free
# Under REPEATABLE READ every snapshot is the transaction's: judged exactly.
permutation x_begin t_add t_rr lk_hold t_call x_commit lk_free t_commit
