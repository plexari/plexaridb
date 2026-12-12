# Isolation test: a build that publishes while a parallel statement runs
#
# A parallel statement's leader pins its store base at executor start; its
# workers map the base current when they start.  A build that publishes in
# between supersedes the leader's base, as does a build after an earlier
# statement pinned the transaction's base.  The workers map the leader's
# version -- the build linked it under a versioned name, since a transaction
# that may run a parallel plan registered it -- so every statement here
# answers its snapshot's count, with no 40001.  A worker must neither
# refuse (which fails the statement) nor quietly return no rows on a newer
# base: a Parallel Append marks a partial branch finished once any
# participant completes it, so the leader would skip that branch and the
# count would come out short (2000 where 4000 is right).
#
# The statement is held between its leader's executor start and its
# workers' launch by an InitPlan that waits on an advisory lock (the Gather
# evaluates it before its workers start), while session b inserts a node and
# an edge below every fixture id and builds, so the two bases' positions
# differ.  Each statement runs through bmp437_check, which prints the count
# and the snapshot's, or the error a statement raised instead.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'BMP437';
    DELETE FROM pdb_nodes WHERE node_type = 'BMP437';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 9437000 + i * 10, 'BMP437', ARRAY['BMP437'] FROM generate_series(1, 2000) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 9437000 + i * 10, 9437000 + (i % 2000 + 1) * 10, 'BMP437' FROM generate_series(1, 2000) i;
    -- The spec's own table is read by a prepared statement too: no
    -- autovacuum on it either.
    CREATE TABLE IF NOT EXISTS bmp437_ids (id bigint) WITH (autovacuum_enabled = off);
    TRUNCATE bmp437_ids;
    INSERT INTO bmp437_ids SELECT 9437000 + i * 10 FROM generate_series(1, 2000) i;
    ANALYZE bmp437_ids;
    -- Priced high, fast at run time: a Parallel Append orders its branch
    -- first, where the workers start.
    CREATE OR REPLACE FUNCTION bmp437_priced(t text) RETURNS boolean
    LANGUAGE plpgsql IMMUTABLE PARALLEL SAFE COST 100000 AS $f$ BEGIN RETURN t IS NOT NULL; END $f$;
    CREATE OR REPLACE FUNCTION bmp437_check(q text, snapshot_count bigint) RETURNS text
    LANGUAGE plpgsql AS $f$
    DECLARE
        n bigint;
    BEGIN
        EXECUTE q INTO n;
        RETURN CASE WHEN n = snapshot_count THEN 'the snapshot''s ' || n
                    ELSE 'gave ' || n || ' where ' || snapshot_count END;
    EXCEPTION WHEN serialization_failure THEN
        RETURN 'refused: ' || SQLERRM;
    END $f$;
    -- The exact count, else the count given or the error raised.
    CREATE OR REPLACE FUNCTION bmp437_exact(q text, snapshot_count bigint) RETURNS text
    LANGUAGE plpgsql AS $f$
    DECLARE
        n bigint;
    BEGIN
        EXECUTE q INTO n;
        RETURN CASE WHEN n = snapshot_count THEN 'the snapshot''s ' || n
                    ELSE 'gave ' || n || ' where ' || snapshot_count END;
    EXCEPTION WHEN OTHERS THEN
        RETURN 'raised ' || SQLSTATE;
    END $f$;
    CREATE OR REPLACE FUNCTION bmp437_plan(q text) RETURNS text
    LANGUAGE plpgsql AS $f$
    DECLARE
        line text;
        shape text := 'serial';
    BEGIN
        FOR line IN EXECUTE 'EXPLAIN (COSTS OFF) ' || q LOOP
            IF line LIKE '%Parallel Append%' THEN shape := 'parallel append';
            ELSIF line LIKE '%Gather%' AND shape = 'serial' THEN shape := 'parallel';
            END IF;
        END LOOP;
        RETURN shape;
    END $f$;
}

setup
{
    DO $$ BEGIN PERFORM pdb_graph_store_build(); END $$;
    -- The plans checked below are chosen from this fixture's statistics,
    -- not whatever autovacuum last sampled (an earlier spec's rows, or
    -- none: no BMP437 node, so one row a branch and a Gather each).
    -- Autovacuum is off, while the spec runs, on every table the prepared
    -- statements read: an automatic ANALYZE or VACUUM of any of them in
    -- the middle of a permutation invalidates the prepared plans, and a
    -- plan made again inside the transaction that has written is serial,
    -- so the permutations that run a cached parallel plan over the
    -- transaction's own writes would test a serial one.  The tables are
    -- found, not named: pdb_edges_undirected is a view over views, and
    -- its plan depends on every table under them (the edge types and
    -- their counts among them), whether or not the plan scans it.  Each
    -- table's setting before the spec is kept, once, and the teardown
    -- puts it back.  The three tables that hold the fixture's rows are
    -- also analyzed by name, where a reader looks for it.
    ANALYZE pdb_nodes, pdb_edges_topology, pdb_edge_payload;
    CREATE TABLE IF NOT EXISTS bmp437_autovacuum (rel regclass PRIMARY KEY, setting text);
    INSERT INTO bmp437_autovacuum
    WITH RECURSIVE read_rel(oid) AS (
        SELECT unnest(ARRAY['pdb_nodes'::regclass, 'pdb_edges_undirected'::regclass])::oid
        UNION
        SELECT d.refobjid
          FROM read_rel
          JOIN pg_rewrite r ON r.ev_class = read_rel.oid
          JOIN pg_depend d ON d.classid = 'pg_rewrite'::regclass AND d.objid = r.oid
                          AND d.refclassid = 'pg_class'::regclass)
    SELECT c.oid::regclass,
           (SELECT split_part(o, '=', 2) FROM unnest(c.reloptions) o
             WHERE o LIKE 'autovacuum_enabled=%')
      FROM read_rel JOIN pg_class c ON c.oid = read_rel.oid
     WHERE c.relkind = 'r'
    ON CONFLICT (rel) DO NOTHING;
    DO $$
    DECLARE
        r record;
    BEGIN
        FOR r IN SELECT rel FROM bmp437_autovacuum LOOP
            EXECUTE format('ALTER TABLE %s SET (autovacuum_enabled = off)', r.rel);
            EXECUTE format('ANALYZE %s', r.rel);
        END LOOP;
    END $$;
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'BMP437';
    DELETE FROM pdb_nodes WHERE node_type = 'BMP437';
    DROP TABLE IF EXISTS bmp437_ids;
    DROP FUNCTION IF EXISTS bmp437_priced(text);
    DROP FUNCTION IF EXISTS bmp437_check(text, bigint);
    DROP FUNCTION IF EXISTS bmp437_exact(text, bigint);
    DROP FUNCTION IF EXISTS bmp437_plan(text);
    DO $$
    DECLARE
        r record;
    BEGIN
        FOR r IN SELECT rel, setting FROM bmp437_autovacuum LOOP
            IF r.setting IS NULL THEN
                EXECUTE format('ALTER TABLE %s RESET (autovacuum_enabled)', r.rel);
            ELSE
                EXECUTE format('ALTER TABLE %s SET (autovacuum_enabled = %L)', r.rel, r.setting);
            END IF;
        END LOOP;
    END $$;
    DROP TABLE bmp437_autovacuum;
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

session lk
step lk_hold    { SELECT pg_advisory_lock(4370); }
step lk_free    { SELECT pg_advisory_unlock(4370); }

session q
step q_par      {
    RESET ALL;
    DEALLOCATE ALL;
    -- The session's temporary schema, which an edge insert creates the
    -- first time: created later, it would change the search path a
    -- prepared plan was made under, and replan it.
    CREATE TEMP TABLE IF NOT EXISTS bmp437_session (x int);
    SET parallel_setup_cost = 0;
    SET parallel_tuple_cost = 0;
    SET min_parallel_table_scan_size = 0;
    SET max_parallel_workers_per_gather = 2;
}
step q_nonaware { SET min_parallel_table_scan_size = '1GB'; }
step q_nested   { SET enable_hashjoin = off; SET enable_mergejoin = off; }
step q_noleader { SET parallel_leader_participation = off; }
# Parallel Append over pdb_edges_undirected's two branches (parallel-aware
# scans, or, after q_nonaware, scans that one participant runs whole).
step q_union    {
    SELECT bmp437_plan('SELECT count(*) FROM pdb_edges_undirected WHERE edge_type = ''BMP437''') AS plan;
    SELECT bmp437_check('SELECT count(*) FROM pdb_edges_undirected WHERE edge_type = ''BMP437''
        AND (SELECT count(*) FROM (SELECT pg_advisory_lock_shared(4370)) a) = 1', 4000) AS undirected;
}
# One parallel-aware scan, no Append.
step q_nodes    {
    SELECT bmp437_check('SELECT count(*) FROM pdb_nodes WHERE node_type = ''BMP437''
        AND (SELECT count(*) FROM (SELECT pg_advisory_lock_shared(4370)) a) = 1', 2000) AS nodes;
}
# A worker's index fetch into pdb_nodes on a parallel nested loop's inner side.
step q_fetch    {
    SELECT bmp437_plan('SELECT count(n.node_type) FROM bmp437_ids w JOIN pdb_nodes n ON n.node_id = w.id') AS plan;
    SELECT bmp437_check('SELECT count(n.node_type) FROM bmp437_ids w JOIN pdb_nodes n ON n.node_id = w.id
        WHERE (SELECT count(*) FROM (SELECT pg_advisory_lock_shared(4370)) a) = 1', 2000) AS fetched;
}
# A Parallel Append whose last branch -- the leader's first, the cheaper by
# estimate -- is the slow one at run time, so the workers reach the other
# branch before the leader does.  This is the order in which a worker
# returning nothing would make the leader skip a whole branch.
step q_skew     {
    SELECT bmp437_plan('SELECT count(*) FROM (
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND bmp437_priced(node_type)
        UNION ALL
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND md5(repeat(node_type, 20000)) IS NOT NULL) u') AS plan;
    SELECT bmp437_check('SELECT count(*) FROM (
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND bmp437_priced(node_type)
        UNION ALL
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND md5(repeat(node_type, 20000)) IS NOT NULL) u
        WHERE (SELECT count(*) FROM (SELECT pg_advisory_lock_shared(4370)) a) = 1', 4000) AS skewed;
}
step q_unlock   { SELECT pg_advisory_unlock_all(); }
step q_begin    { BEGIN ISOLATION LEVEL READ COMMITTED; }
step q_read     { SELECT count(*) AS first_read FROM pdb_nodes WHERE node_type = 'BMP437'; }
# The same Append in a transaction an earlier statement pinned: 2002 nodes
# a branch now.
step q_skew_now {
    SELECT bmp437_check('SELECT count(*) FROM (
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND bmp437_priced(node_type)
        UNION ALL
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND md5(repeat(node_type, 20000)) IS NOT NULL) u', 4004) AS skewed;
}
# The same after rows the pinned base lacked -- committed but not built --
# went into the newer base: the workers read them from the journal, as
# their leader does, not from the buffer the build emptied.  2004 a branch.
step q_skew_all {
    SELECT bmp437_check('SELECT count(*) FROM (
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND bmp437_priced(node_type)
        UNION ALL
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND md5(repeat(node_type, 20000)) IS NOT NULL) u', 4008) AS skewed;
}
step q_union_all {
    SELECT bmp437_check('SELECT count(*) FROM pdb_edges_undirected WHERE edge_type = ''BMP437''', 4004) AS undirected;
}
step q_commit   { COMMIT; }
# Plans prepared, and run once, before the transaction writes: a plan made
# while it has uncommitted writes is serial (q_plan_after), so these cached
# parallel plans are what reads the writes in parallel -- the leader ships
# its staged writes to their workers.
step q_prep     {
    PREPARE skewq AS SELECT count(*) FROM (
        SELECT node_id FROM pdb_nodes WHERE node_type = 'BMP437' AND bmp437_priced(node_type)
        UNION ALL
        SELECT node_id FROM pdb_nodes WHERE node_type = 'BMP437' AND md5(repeat(node_type, 20000)) IS NOT NULL) u;
    PREPARE unionq AS SELECT count(*) FROM pdb_edges_undirected WHERE edge_type = 'BMP437';
    PREPARE fetchq AS SELECT count(n.node_type) FROM bmp437_ids w JOIN pdb_nodes n ON n.node_id = w.id;
    EXECUTE skewq;
    EXECUTE unionq;
    EXECUTE fetchq;
}
step q_exec     {
    SELECT bmp437_plan('EXECUTE skewq') AS skew_plan;
    EXECUTE skewq;
    SELECT bmp437_plan('EXECUTE unionq') AS union_plan;
    EXECUTE unionq;
}
step q_exec_fetch {
    SELECT bmp437_plan('EXECUTE fetchq') AS fetch_plan;
    EXECUTE fetchq;
}
# The same Append planned now, in the writing transaction: serial.
step q_plan_after {
    SELECT bmp437_plan('SELECT count(*) FROM (
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND bmp437_priced(node_type)
        UNION ALL
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND md5(repeat(node_type, 20000)) IS NOT NULL) u') AS fresh_plan;
}
# The transaction's own uncommitted additions: two nodes (and their ids for
# the fetch) and an edge.
step q_add_own  {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9437003, 'BMP437', ARRAY['BMP437']), (9437004, 'BMP437', ARRAY['BMP437']);
    INSERT INTO bmp437_ids VALUES (9437003), (9437004);
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (9437010, 9437030, 'BMP437');
}
# The skewed Append with two more nodes in each branch than the base holds.
step q_skew_add {
    SELECT bmp437_exact('SELECT count(*) FROM (
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND bmp437_priced(node_type)
        UNION ALL
        SELECT node_id FROM pdb_nodes WHERE node_type = ''BMP437'' AND md5(repeat(node_type, 20000)) IS NOT NULL) u', 4004) AS skewed;
}
# pdb_edges_undirected with one more edge than the base: 2001 both ways.
step q_union_add {
    SELECT bmp437_exact('SELECT count(*) FROM pdb_edges_undirected WHERE edge_type = ''BMP437''', 4002) AS undirected;
}
# Index fetches of the two added nodes, among the 2000.
step q_fetch_add {
    SELECT bmp437_plan('SELECT count(n.node_type) FROM bmp437_ids w JOIN pdb_nodes n ON n.node_id = w.id') AS plan;
    SELECT bmp437_exact('SELECT count(n.node_type) FROM bmp437_ids w JOIN pdb_nodes n ON n.node_id = w.id', 2002) AS fetched;
}

session b
# Committed, not built: the delta's additions.
step b_add      {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9437003, 'BMP437', ARRAY['BMP437']), (9437004, 'BMP437', ARRAY['BMP437']);
    INSERT INTO bmp437_ids VALUES (9437003), (9437004);
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (9437010, 9437030, 'BMP437');
}
step b_build    {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (9437001, 'BMP437', ARRAY['BMP437']), (9437002, 'BMP437', ARRAY['BMP437']);
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (9437001, 9437002, 'BMP437');
    SELECT pdb_graph_store_build() IS NOT NULL AS rebuilt;
}

# A build mid-statement, the leader participating.
permutation q_par lk_hold q_union b_build lk_free q_unlock
permutation q_par q_nonaware lk_hold q_union b_build lk_free q_unlock
permutation q_par lk_hold q_nodes b_build lk_free q_unlock
permutation q_par q_nested lk_hold q_fetch b_build lk_free q_unlock
permutation q_par lk_hold q_skew b_build lk_free q_unlock
# The same without the leader: every scan is a worker's.
permutation q_par q_nonaware q_noleader lk_hold q_union b_build lk_free q_unlock
permutation q_par q_nested q_noleader lk_hold q_fetch b_build lk_free q_unlock
# A transaction pinned by an earlier statement, after another session's build.
permutation q_par q_begin q_read b_build q_skew_now q_commit
permutation q_par b_add q_begin q_read b_build q_skew_all q_union_all q_commit
permutation q_par q_noleader b_add q_begin q_read b_build q_skew_all q_union_all q_commit
# Rows the base does not hold -- committed but not built, and the
# transaction's own uncommitted ones -- reach every participant, so a branch
# only workers run returns them too: exact counts (4004 for the Append,
# 4002 for the view, 2002 for the fetch), leader participating or not.
permutation q_par b_add q_skew_add q_union_add
permutation q_par q_noleader b_add q_skew_add q_union_add
permutation q_par q_nested b_add q_fetch_add
permutation q_par q_prep q_begin q_add_own q_exec q_plan_after q_commit
permutation q_par q_noleader q_prep q_begin q_add_own q_exec q_commit
permutation q_par q_nested q_prep q_begin q_add_own q_exec_fetch q_commit
permutation q_par q_nested q_noleader q_prep q_begin q_add_own q_exec_fetch q_commit
