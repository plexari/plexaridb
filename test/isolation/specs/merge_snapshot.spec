# Under REPEATABLE READ and SERIALIZABLE a MERGE matches under its
# transaction's snapshot, which does not see a pattern another transaction
# created and committed after the snapshot was taken -- whether this MERGE
# waited for that transaction or found the lock already free.  The graph
# tables take no predicate locks, so SSI does not see the conflict.  A
# MERGE about to create under a transaction snapshot therefore raises a
# serialization failure when the pattern's last creator committed but is
# invisible to the snapshot (cypher_merge_lock.c, the creator table).
# READ COMMITTED matches under a new snapshot and sees it.  A creator that
# rolled back raises nothing, and nor does another pattern that shares the
# lock's stripe: the table compares the pattern, not the stripe.
#
# Braces are spelled chr(123)/chr(125): the spec lexer ends a block at a
# literal brace.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type LIKE 'W350%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'W350%';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
      (9350011, 'W350A', ARRAY['W350A'], jsonb_build_object('i', 1)),
      (9350012, 'W350A', ARRAY['W350A'], jsonb_build_object('i', 2));
    -- The relationship's type registered beforehand: a type's first
    -- registration conflicts under REPEATABLE READ on its own.
    SELECT pdb_edge_type_id('W350RS');

    CREATE OR REPLACE FUNCTION w350_merge(label text, k int) RETURNS bigint
    LANGUAGE sql AS $f$
        SELECT count(*) FROM pdb_cypher(
            'MERGE (n:' || label || ' ' || chr(123) || 'k: $k' || chr(125) || ') RETURN n',
            jsonb_build_object('k', k))
    $f$;
    CREATE OR REPLACE FUNCTION w350_merge_rel() RETURNS bigint
    LANGUAGE sql AS $f$
        SELECT count(*) FROM pdb_cypher(
            'MATCH (a:W350A ' || chr(123) || 'i: 1' || chr(125) || '), '
            || '(b:W350A ' || chr(123) || 'i: 2' || chr(125) || ') '
            || 'MERGE (a)-[r:W350RS]->(b) RETURN r')
    $f$;
    CREATE OR REPLACE FUNCTION w350_stripe(label text, k int) RETURNS int
    LANGUAGE plpgsql AS $f$
    DECLARE s int;
    BEGIN
        BEGIN
            PERFORM pdb_merge_lock_node(ARRAY[label], jsonb_build_object('k', k));
            SELECT objid::int INTO s FROM pg_locks
             WHERE locktype = 'advisory' AND objsubid = 5 AND pid = pg_backend_pid();
            RAISE EXCEPTION 'w350 probe';
        EXCEPTION WHEN raise_exception THEN NULL;
        END;
        RETURN s;
    END $f$;
    -- A W350Q key on the stripe of W350S's key 1: another pattern.
    DROP TABLE IF EXISTS w350_same;
    CREATE TABLE w350_same (k1 int, k2 int);
    DO $f$
    DECLARE k int := 1; s int := w350_stripe('W350S', 1);
    BEGIN
        WHILE w350_stripe('W350Q', k) <> s LOOP k := k + 1; END LOOP;
        INSERT INTO w350_same VALUES (1, k);
    END $f$;
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type LIKE 'W350%';
    DELETE FROM pdb_nodes WHERE node_type LIKE 'W350%';
    DROP TABLE IF EXISTS w350_same;
    DROP FUNCTION IF EXISTS w350_merge(text, int);
    DROP FUNCTION IF EXISTS w350_merge_rel();
    DROP FUNCTION IF EXISTS w350_stripe(text, int);
}

session t
step t_rc        { BEGIN ISOLATION LEVEL READ COMMITTED; SELECT 1 AS t_snapshot; }
step t_rr        { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT 1 AS t_snapshot; }
step t_sr        { BEGIN ISOLATION LEVEL SERIALIZABLE; SELECT 1 AS t_snapshot; }
step t_merge     { SELECT w350_merge('W350N', 1) AS t_rows; }
step t_merge_rel { SELECT w350_merge_rel() AS t_rows; }
step t_merge_k1  { SELECT w350_merge('W350S', k1) AS t_rows FROM w350_same; }
step t_commit    { COMMIT; }
step t_rollback  { ROLLBACK; }

session s2
step s2_begin    { BEGIN; }
step s2_savept   { SAVEPOINT w350; }
step s2_rb_savept { ROLLBACK TO SAVEPOINT w350; }
step s2_merge    { SELECT w350_merge('W350N', 1) AS s2_rows; }
step s2_merge_rel { SELECT w350_merge_rel() AS s2_rows; }
step s2_merge_k2 { SELECT w350_merge('W350Q', k2) AS s2_rows FROM w350_same; }
step s2_commit   { COMMIT; }
step s2_rollback { ROLLBACK; }
step s2_count    {
    SELECT node_type, count(*) AS nodes FROM pdb_nodes
     WHERE node_type LIKE 'W350%' AND node_type <> 'W350A'
     GROUP BY node_type ORDER BY node_type;
    SELECT count(*) AS edges FROM pdb_edges WHERE edge_type = 'W350RS';
}

# The other session's MERGE commits after t's snapshot, without t waiting.
# READ COMMITTED: t matches its node.
permutation t_rc s2_merge t_merge t_commit s2_count
# REPEATABLE READ and SERIALIZABLE: t cannot see it, and refuses to create.
permutation t_rr s2_merge t_merge t_commit s2_count
permutation t_sr s2_merge t_merge t_commit s2_count
# The same for a relationship between two existing nodes, which writes no
# node: refused at the MERGE.
permutation t_rr s2_merge_rel t_merge_rel t_commit s2_count
# t waits for the creator, which then commits: refused.
permutation s2_begin s2_merge t_rr t_merge s2_commit t_commit s2_count
# t waits for the creator, which then rolls back: t creates, no error.
permutation s2_begin s2_merge t_rr t_merge s2_rollback t_commit s2_count
# The other session creates the pattern in a savepoint it rolls back, then
# commits: the creation never happened and is not recorded, so t creates
# the pattern, no error.  t rolls back: two REPEATABLE READ transactions
# that both write nodes also meet on the store's node epoch row at commit.
permutation t_rr s2_begin s2_savept s2_merge s2_rb_savept s2_commit t_merge t_rollback s2_count
# Another pattern on the same stripe: t waits (the stripe is shared), then
# creates its own pattern, no error.  t rolls back: two REPEATABLE READ
# transactions that both write nodes also meet on the store's node epoch
# row at commit, which is not what this tests.
permutation s2_begin s2_merge_k2 t_rr t_merge_k1 s2_commit t_rollback s2_count
