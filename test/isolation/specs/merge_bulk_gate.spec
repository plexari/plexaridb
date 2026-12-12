# A MERGE statement of many patterns takes its graph's gate before its
# pattern locks (cypher_merge_lock.c).  The pattern locks are stripes,
# sorted within a statement and held to the end of the transaction, so two
# transactions of two such statements each would wait for a stripe the
# other holds, though no pattern of one is a pattern of the other; at the
# gate the later transaction waits holding nothing, and both commit.  A
# MERGE of one pattern takes no gate and does not wait for the load.
# A statement that stays under the gate's count of stripes takes none
# either.  A MERGE of a path over many rows is a load like any other.
# Under plexaridb.tenant_id a load takes the graph's gate in share mode and
# its tenant's own exclusively: one tenant's load does not hold up
# another's, and an unscoped load takes its turn with both.  A session
# that changes its tenant between two loads of one transaction raises its
# hold on the graph's gate, and two of those deadlock: the documented
# exception, and one is let go.
#
# Braces are spelled chr(123)/chr(125): the spec lexer ends a block at a
# literal brace.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'W691R';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'W691%';

    -- MERGE a hundred nodes of the label, k from base + 1; the rows answered.
    CREATE OR REPLACE FUNCTION w691_load(label text, base int) RETURNS bigint
    LANGUAGE sql AS $f$
        SELECT count(*) FROM pdb_cypher(
            'UNWIND range(1, 100) AS i MERGE (n:' || label || ' ' || chr(123)
            || 'k: i + $base' || chr(125) || ') RETURN n',
            jsonb_build_object('base', base))
    $f$;
    CREATE OR REPLACE FUNCTION w691_merge(label text, k int) RETURNS bigint
    LANGUAGE sql AS $f$
        SELECT count(*) FROM pdb_cypher(
            'MERGE (n:' || label || ' ' || chr(123) || 'k: $k' || chr(125) || ') RETURN n',
            jsonb_build_object('k', k))
    $f$;
    -- MERGE a hundred two-node paths, k from base + 1.
    CREATE OR REPLACE FUNCTION w691_load_path(label text, base int) RETURNS bigint
    LANGUAGE sql AS $f$
        SELECT count(*) FROM pdb_cypher(
            'UNWIND range(1, 100) AS i MERGE (a:' || label || ' ' || chr(123)
            || 'k: i + $base' || chr(125) || ')-[r:W691R]->(b:' || label || 'X '
            || chr(123) || 'k: i + $base' || chr(125) || ') RETURN r',
            jsonb_build_object('base', base))
    $f$;
    -- MERGE the nodes of W691S whose keys are given, in one statement.
    CREATE OR REPLACE FUNCTION w691_merge_keys(ks int[]) RETURNS bigint
    LANGUAGE sql AS $f$
        SELECT count(*) FROM pdb_cypher(
            'UNWIND $ks AS k MERGE (n:W691S ' || chr(123) || 'k: k' || chr(125) || ') RETURN n',
            jsonb_build_object('ks', to_jsonb(ks)))
    $f$;
    -- The stripe a node pattern's MERGE lock takes, read from pg_locks in a
    -- block that rolls back and so releases it.
    CREATE OR REPLACE FUNCTION w691_stripe(label text, k int) RETURNS int
    LANGUAGE plpgsql AS $f$
    DECLARE s int;
    BEGIN
        BEGIN
            PERFORM pdb_merge_lock_node(ARRAY[label], jsonb_build_object('k', k));
            SELECT objid::int INTO s FROM pg_locks
             WHERE locktype = 'advisory' AND objsubid = 5 AND pid = pg_backend_pid();
            RAISE EXCEPTION 'w691 probe';
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
        RETURN s;
    END $f$;
    -- A key of W691S on a stripe neither of s1's loads takes.
    DROP TABLE IF EXISTS w691_free;
    CREATE TABLE w691_free AS
    SELECT k FROM generate_series(1, 2000) AS k
     WHERE w691_stripe('W691S', k) NOT IN (
           SELECT w691_stripe('W691A', i) FROM generate_series(1, 100) AS i
           UNION ALL
           SELECT w691_stripe('W691A', i) FROM generate_series(1001, 1100) AS i)
     ORDER BY k LIMIT 20;
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'W691R';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'W691%';
    DROP TABLE IF EXISTS w691_free;
    DROP FUNCTION IF EXISTS w691_load(text, int);
    DROP FUNCTION IF EXISTS w691_load_path(text, int);
    DROP FUNCTION IF EXISTS w691_merge_keys(int[]);
    DROP FUNCTION IF EXISTS w691_merge(text, int);
    DROP FUNCTION IF EXISTS w691_stripe(text, int);
}

session s1
step s1_begin   { BEGIN; }
step s1_load1   { SELECT w691_load('W691A', 0) AS s1_rows; }
step s1_load2   { SELECT w691_load('W691A', 1000) AS s1_rows; }
step s1_path1   { SELECT w691_load_path('W691C', 0) AS s1_rows; }
step s1_path2   { SELECT w691_load_path('W691C', 1000) AS s1_rows; }
step s1_commit  { COMMIT; }

session s2
step s2_begin   { BEGIN; }
step s2_load1   { SELECT w691_load('W691B', 0) AS s2_rows; }
step s2_load2   { SELECT w691_load('W691B', 1000) AS s2_rows; }
step s2_path1   { SELECT w691_load_path('W691D', 0) AS s2_rows; }
step s2_path2   { SELECT w691_load_path('W691D', 1000) AS s2_rows; }
step s2_commit  { COMMIT; }

session s3
step s3_merge   { SELECT w691_merge('W691S', min(k)) AS s3_rows FROM w691_free; }
# Twenty patterns in one statement, and the gates this session then holds.
step s3_twenty  {
    BEGIN;
    SELECT w691_merge_keys(array_agg(k)) AS s3_rows FROM w691_free;
    SELECT count(*) AS s3_gates FROM pg_locks
     WHERE locktype = 'advisory' AND objsubid IN (13, 14) AND pid = pg_backend_pid();
    COMMIT;
}
step s3_check   {
    SELECT node_type, coalesce(properties->>'tenant_id', '-') AS tenant, count(*) AS nodes
      FROM pdb_nodes WHERE node_type LIKE 'W691%'
     GROUP BY 1, 2 ORDER BY 1, 2;
}

session ta
setup           { SET plexaridb.tenant_id = 'w691_a'; }
step ta_begin   { BEGIN; }
step ta_load1   { SELECT w691_load('W691T', 0) AS ta_rows; }
step ta_load2   { SELECT w691_load('W691T', 1000) AS ta_rows; }
step ta_commit  { COMMIT; }

session ta2
setup           { SET plexaridb.tenant_id = 'w691_a'; }
step ta2_begin  { BEGIN; }
step ta2_load1  { SELECT w691_load('W691V', 0) AS ta2_rows; }
step ta2_load2  { SELECT w691_load('W691V', 1000) AS ta2_rows; }
step ta2_commit { COMMIT; }

# A session that loads under a tenant, then with none, in one transaction.
session x1
setup           { SET deadlock_timeout = '10ms'; }
step x1_begin   { BEGIN; SET LOCAL plexaridb.tenant_id = 'w691_a'; }
step x1_load    { SELECT w691_load('W691T', 0) AS x1_rows; }
step x1_unscope { SET LOCAL plexaridb.tenant_id = ''; }
step x1_load2   { SELECT w691_load('W691E', 0) AS x1_rows; }
step x1_end     { ROLLBACK; }

session x2
setup           { SET deadlock_timeout = '100s'; }
step x2_begin   { BEGIN; SET LOCAL plexaridb.tenant_id = 'w691_b'; }
step x2_load    { SELECT w691_load('W691T', 0) AS x2_rows; }
step x2_unscope { SET LOCAL plexaridb.tenant_id = ''; }
step x2_load2   { SELECT w691_load('W691F', 0) AS x2_rows; }
step x2_commit  { COMMIT; }

session tb
setup           { SET plexaridb.tenant_id = 'w691_b'; }
step tb_load    { SELECT w691_load('W691T', 0) AS tb_rows; }

# Two transactions of two loads each, on labels of their own: the second
# waits at the gate for the first to commit, and both commit everything.
permutation s1_begin s2_begin s1_load1 s2_load1 s1_load2 s1_commit s2_load2 s2_commit s3_check

# A MERGE of one pattern, on a stripe the open load does not hold, commits
# beside it: it takes no gate.
permutation s1_begin s1_load1 s1_load2 s3_merge s1_commit s3_check

# Another tenant's load of the same patterns runs beside an open one.
permutation ta_begin ta_load1 tb_load ta_load2 ta_commit s3_check

# An unscoped load waits for a tenant's open load, and both commit.
permutation ta_begin s2_begin ta_load1 s2_load1 ta_load2 ta_commit s2_load2 s2_commit s3_check

# Two sessions of one tenant, two loads each: the second waits at the
# tenant's gate, and both commit.
permutation ta_begin ta2_begin ta_load1 ta2_load1 ta_load2 ta_commit ta2_load2 ta2_commit s3_check

# A tenant's load waits for an open unscoped load.
permutation s1_begin s1_load1 tb_load s1_load2 s1_commit s3_check

# Twenty patterns in one statement take no gate, and do not wait for the
# open load.
permutation s1_begin s1_load1 s1_load2 s3_twenty s1_commit s3_check

# Two transactions of two path MERGEs each over a hundred rows: turns, and
# both commit.
permutation s1_begin s2_begin s1_path1 s2_path1 s1_path2 s1_commit s2_path2 s2_commit s3_check

# The tenant changed between two loads of one transaction, in two
# sessions: each holds the graph's gate in share mode and asks for it
# exclusively.  The one with the short deadlock timeout is let go.
permutation x1_begin x2_begin x1_load x2_load x1_unscope x2_unscope x2_load2 x1_load2 x1_end x2_commit s3_check
