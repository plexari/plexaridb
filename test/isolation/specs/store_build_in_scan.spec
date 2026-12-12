# Isolation test: a build run while an older snapshot of the same backend
# is still reading
#
# The building backend maps the base it publishes, and every snapshot it
# still holds reads that base afterwards: the snapshot of an outer
# statement that scans pdb_nodes and calls, per row, a function that
# builds, and the snapshot of a cursor opened before the build and fetched
# after it.  Another session commits a node after those snapshots were
# taken and before the build.  The build's own snapshot sees that node;
# the older ones do not.  Folded into the base, the node would be counted
# by their next read.  The fold asks every snapshot of the backend's
# running queries whether it sees the node, so it stays in the delta, and
# each older read counts its snapshot's three nodes.
#
# A session holding a transaction id open across both snapshots gives the
# outer statement's snapshot the same xmin as the build's, so the xmin
# alone cannot tell them apart.  Cursors close in any order, and a cursor
# that a rolled-back savepoint or a failed statement ended leaves nothing
# for a later build to ask.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926400 AND 926499
                             OR to_node BETWEEN 926400 AND 926499;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926400 AND 926499;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'IsoBuildInScan', ARRAY['IsoBuildInScan'] FROM generate_series(926401, 926403) i;
    CREATE OR REPLACE FUNCTION public.iso_build_in_scan(id bigint) RETURNS boolean
    LANGUAGE plpgsql AS $$
    BEGIN
        IF id = 926401 THEN
            PERFORM pg_advisory_lock(926400);
            PERFORM pg_advisory_unlock(926400);
            PERFORM pdb_graph_store_build();
        END IF;
        RETURN true;
    END $$;
}
setup
{
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 926400 AND 926499
                             OR to_node BETWEEN 926400 AND 926499;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 926400 AND 926499;
    COMMIT;
    DROP FUNCTION IF EXISTS public.iso_build_in_scan(bigint);
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
}

session scanner
# Each row passes the build in WHERE, then counts the graph again in a
# subquery evaluated per row under the outer statement's snapshot -- after
# the build has published its base and this backend has mapped it.
step scan_and_build
{
    SELECT a.node_id,
           (SELECT count(*) FROM pdb_nodes b
             WHERE b.node_id BETWEEN 926400 AND 926499 AND b.node_id <> a.node_id) + 1 AS nodes_seen
      FROM pdb_nodes a
     WHERE a.node_id BETWEEN 926400 AND 926499
       AND public.iso_build_in_scan(a.node_id)
     ORDER BY a.node_id;
}
step after { SELECT count(*) AS nodes FROM pdb_nodes WHERE node_id BETWEEN 926400 AND 926499; }

session holder
step hold    { BEGIN; SELECT txid_current() IS NOT NULL AS has_xid; }
step release { COMMIT; }

session reader
step c_open      { BEGIN;
                   DECLARE c1 CURSOR FOR SELECT count(*) AS c1_nodes FROM pdb_nodes
                    WHERE node_id BETWEEN 926400 AND 926499;
                   DECLARE c2 CURSOR FOR SELECT count(*) AS c2_nodes FROM pdb_nodes
                    WHERE node_id BETWEEN 926400 AND 926499; }
step c_close1    { CLOSE c1; }
step c_fetch1    { FETCH ALL FROM c1; }
step c_fetch2    { FETCH ALL FROM c2; }
step c_build     { SELECT pdb_graph_store_build() IS NOT NULL AS built;  -- bare-build: the build under the open cursors is this spec's subject
}
step c_held      { SELECT substring(pdb_graph_store_info()::text from 'build_fold_held=-?[0-9]+') AS fold;  -- build-generation: read in the transaction that just ran the build, before any other session builds
}
step c_count     { SELECT count(*) AS nodes FROM pdb_nodes WHERE node_id BETWEEN 926400 AND 926499; }
step c_done      { COMMIT; }
step sub_cursor  { BEGIN; SAVEPOINT s;
                   DECLARE c3 CURSOR FOR SELECT count(*) FROM pdb_nodes
                    WHERE node_id BETWEEN 926400 AND 926499; }
step sub_rollback { ROLLBACK TO SAVEPOINT s; }
step fail_portal { SELECT 1 / (node_id - 926402) FROM pdb_nodes
                    WHERE node_id BETWEEN 926400 AND 926499 ORDER BY node_id; }

session writer
step lock     { SELECT pg_advisory_lock(926400) IS NOT NULL AS locked; }
step ins_node { INSERT INTO pdb_nodes (node_id, node_type, node_labels)
                VALUES (926404, 'IsoBuildInScan', ARRAY['IsoBuildInScan']); }
step unlock   { SELECT pg_advisory_unlock(926400) AS unlocked; }

permutation lock scan_and_build ins_node unlock after
# The outer statement's snapshot and the build's share an xmin.
permutation hold lock scan_and_build ins_node unlock after release
# A cursor opened before the build and fetched after it, alone and with
# another cursor closed first.
permutation c_open ins_node c_build c_held c_fetch1 c_fetch2 c_done after
permutation c_open ins_node c_close1 c_build c_held c_fetch2 c_done after
# A cursor a rolled-back savepoint ended, and a statement that failed, hold
# nothing back: the build takes the node in.
permutation sub_cursor ins_node sub_rollback c_build c_held c_count c_done
permutation fail_portal ins_node c_build c_held c_count
