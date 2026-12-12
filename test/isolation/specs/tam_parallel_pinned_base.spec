# Isolation test: a parallel plan in a transaction pinned on an older base
#
# A transaction reads the store base it pinned at its first scan until it
# ends (tam_snapshot_stability.spec).  When another session builds and
# publishes a newer base, a later parallel statement's workers map that
# newer base.  Its rows are still the transaction's snapshot's -- a build
# folds only changes every live snapshot sees alike -- but its TIDs are
# positions in a base the transaction does not read, and a parallel scan's
# participants share a cursor over those positions.
#
# So the build, which a transaction that may run a parallel plan registered
# its base with, links the superseded base under a versioned pgsql_tmp_
# name before it renames the new one in, and the workers map that link: the
# statement answers on the leader's base, its positions and its ctids alike:
#   - in a parallel-aware scan, every participant claims positions of one
#     base from the shared cursor (claiming nothing on another base would
#     lose rows under a Parallel Append, which marks a partial branch
#     finished once any participant completes it:
#     store_build_mid_parallel.spec);
#   - in a scan that is not parallel-aware (a single-copy Gather), the
#     worker reads every row and its ctids name the leader's nodes (a
#     worker on the newer base would hand out a node's ctid from that base,
#     and a TID scan of it on the leader's base would read another node).
# A transaction that could not run a parallel plan when it pinned
# (max_parallel_workers_per_gather = 0) registers nothing; if it raises the
# setting later, a worker it starts after a build finds no link and
# refuses (40001) -- the fail-safe.

# The leader names its base for its workers in plexaridb.parallel_leader_base,
# which only a superuser may set: s1 and s3 read as a role that is not one
# (s1 after SET ROLE, s3 by SET SESSION AUTHORIZATION), so every worker here
# restores the leader's value under a non-superuser, and s1_set shows the
# role cannot set it by hand.
#
# The fixture is 20000 nodes, so a plan without the leader still pays to
# run parallel.  s2 inserts a node below every fixture id and builds while s1 sits idle in
# its transaction, so the build takes it in and the bases' positions differ.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoParBase';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 926000 + i * 10, 'IsoParBase', ARRAY['IsoParBase']
    FROM generate_series(1, 20000) i;

    -- Whether the planner chose a Parallel Seq Scan for the statement: the
    -- steps below assert they ran the plan they mean to.  Called in a
    -- statement of its own: a statement that calls it is never parallel.
    CREATE OR REPLACE FUNCTION iso_par_plan_parallel(q text) RETURNS boolean
    LANGUAGE plpgsql AS $$
    DECLARE
        line text;
        seen boolean := false;
    BEGIN
        FOR line IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP
            seen := seen OR line LIKE '%Parallel Seq Scan%';
        END LOOP;
        RETURN seen;
    END $$;

    DO $$ BEGIN
        CREATE ROLE iso_par_reader NOLOGIN;
    EXCEPTION WHEN duplicate_object THEN NULL;
    END $$;
    GRANT USAGE ON SCHEMA plexaridb TO iso_par_reader;
    GRANT SELECT ON pdb_nodes TO iso_par_reader;
}

setup
{
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
    -- The plans checked below are chosen from this fixture's statistics,
    -- not whatever autovacuum last sampled.
    ANALYZE pdb_nodes;
}

teardown
{
    BEGIN;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoParBase';
    COMMIT;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
    DROP FUNCTION iso_par_plan_parallel(text);
    REVOKE SELECT ON pdb_nodes FROM iso_par_reader;
    REVOKE USAGE ON SCHEMA plexaridb FROM iso_par_reader;
    DROP ROLE iso_par_reader;
}

session s1
setup           { SET ROLE iso_par_reader; }
step s1_set     { SET plexaridb.parallel_leader_base = '1'; }
step s1_begin   { BEGIN ISOLATION LEVEL READ COMMITTED; }
step s1_noworkers { SET LOCAL max_parallel_workers_per_gather = 0; }
step s1_read    { SELECT count(*) AS first_read FROM pdb_nodes WHERE node_type = 'IsoParBase'; }
step s1_force   {
    SET LOCAL parallel_setup_cost = 0;
    SET LOCAL parallel_tuple_cost = 0;
    SET LOCAL min_parallel_table_scan_size = 0;
    SET LOCAL max_parallel_workers_per_gather = 2;
}
step s1_par     {
    SELECT iso_par_plan_parallel(
        'SELECT count(*) FROM pdb_nodes WHERE node_type = ''IsoParBase'' AND node_id % 7 = 1')
        AS parallel_plan;
    SELECT count(*) AS parallel_count FROM pdb_nodes
    WHERE node_type = 'IsoParBase' AND node_id % 7 = 1;
}
step s1_serial  {
    SET LOCAL max_parallel_workers_per_gather = 0;
    SELECT count(*) AS serial_count FROM pdb_nodes
    WHERE node_type = 'IsoParBase' AND node_id % 7 = 1;
}
step s1_noleader {
    SET LOCAL parallel_leader_participation = off;
    SET LOCAL max_parallel_workers_per_gather = 4;
    SELECT iso_par_plan_parallel(
        'SELECT count(*) FROM pdb_nodes WHERE node_type = ''IsoParBase'' AND node_id % 7 = 1')
        AS parallel_plan;
    SELECT count(*) AS no_leader_count FROM pdb_nodes
    WHERE node_type = 'IsoParBase' AND node_id % 7 = 1;
}
step s1_ctid    {
    SET LOCAL debug_parallel_query = on;
    SELECT ctid IS NOT NULL AS worker_ctid FROM pdb_nodes WHERE node_id = 926500;
}
step s1_commit  { COMMIT; }
teardown        { RESET ROLE; }

session s3
setup           { SET SESSION AUTHORIZATION iso_par_reader; }
step s3_begin   { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s3_read    { SELECT count(*) AS first_read FROM pdb_nodes WHERE node_type = 'IsoParBase'; }
step s3_par     {
    SET LOCAL parallel_setup_cost = 0;
    SET LOCAL parallel_tuple_cost = 0;
    SET LOCAL min_parallel_table_scan_size = 0;
    SET LOCAL max_parallel_workers_per_gather = 2;
    SELECT count(*) AS parallel_count FROM pdb_nodes
    WHERE node_type = 'IsoParBase' AND node_id % 7 = 1;
}
step s3_serial  {
    SET LOCAL max_parallel_workers_per_gather = 0;
    SELECT count(*) AS serial_count FROM pdb_nodes
    WHERE node_type = 'IsoParBase' AND node_id % 7 = 1;
}
step s3_commit  { COMMIT; }
teardown        { RESET SESSION AUTHORIZATION; }

session s2
step s2_build {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (926005, 'IsoParBase', ARRAY['IsoParBase']);
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

# The workers read the superseded base the transaction pinned: the same
# count serially, in parallel, and in the next transaction.
permutation s1_begin s1_read s2_build s1_force s1_par s1_commit s1_begin s1_force s1_par s1_serial s1_commit
# The same at REPEATABLE READ.
permutation s3_begin s3_read s2_build s3_par s3_commit s3_begin s3_par s3_serial s3_commit
# A leader that does not scan: every row a worker's, on the leader's base.
permutation s1_begin s1_read s2_build s1_force s1_noleader s1_commit
# A scan that is not parallel-aware in a worker: a ctid of the leader's base.
permutation s1_begin s1_read s2_build s1_ctid s1_commit
# A transaction that read nothing before the build: unaffected.
permutation s2_build s1_begin s1_force s1_par s1_serial s1_commit
# Pinned when it could not run a parallel plan, then raised: the fail-safe.
permutation s1_begin s1_noworkers s1_read s2_build s1_force s1_par s1_commit
# The setting the workers trust is not the role's to set.
permutation s1_set
