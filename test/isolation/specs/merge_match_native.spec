# Isolation test: a MERGE's match reads and locks its node as FOR UPDATE does
#
# A node MERGE whose key the store resolves to its nodes reads each node, checks the
# pattern on it and takes the table's row lock itself
# (plexaridb.merge_match_native) where it would otherwise run a locking
# statement.  What a concurrent writer of the matched node does to the MERGE
# must be what it does to that statement: the MERGE waits for the writer;
# under READ COMMITTED it then judges the writer's committed version -- a node
# deleted or moved off the key is no match and the MERGE creates, a node
# changed elsewhere is matched with its new values, a writer that rolled back
# leaves the node as it was -- and a transaction snapshot fails to serialize.
# Every permutation runs with the switch on and with it off, and each MERGE
# prints its rows and which of the two answered.  The match locks the row it
# read (plexaridb.merge_lock_read_row); each case runs again with that off,
# the lock reading the row again, and a node this transaction wrote before
# its MERGE is matched and locked both ways.  The spec lexer ends a step
# at a closing brace, so a Cypher map is spelled with angle brackets.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_store_node_indexes WHERE owning_constraint = 'iso_merge_native_k';
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoMergeNative';
    DELETE FROM pdb_declared_constraints WHERE constraint_name = 'iso_merge_native_k';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoMergeNative';
    CREATE OR REPLACE FUNCTION public.iso_merge_native_cypher(q text) RETURNS bigint LANGUAGE sql AS
        'SELECT count(*) FROM pdb_cypher(translate($1, ''<>'', chr(123) || chr(125)))';
    -- MERGE on the key: each row's v and whether this MERGE made the node.
    CREATE OR REPLACE FUNCTION public.iso_merge_native(k int) RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE
        c0  bigint := (pdb_expand_cache_stats() ->> 'merge_match_native')::bigint;
        r   text;
    BEGIN
        SELECT coalesce(string_agg(coalesce(p.r ->> 'v', 'no v')
                                   || CASE WHEN p.r ->> 'made' IS NULL THEN ' matched' ELSE ' created' END,
                                   ',' ORDER BY p.r ->> 'v'), '-') INTO r
          FROM pdb_cypher(translate('MERGE (n:IsoMergeNative <k: ' || k || '>) ON CREATE SET n.made = 1 '
                                    'RETURN n.v AS v, n.made AS made', '<>', chr(123) || chr(125))) AS p(r);
        RETURN r || CASE WHEN (pdb_expand_cache_stats() ->> 'merge_match_native')::bigint > c0
                         THEN ' (native)' ELSE ' (statement)' END;
    END $f$;
    SELECT public.iso_merge_native_cypher('CREATE CONSTRAINT iso_merge_native_k FOR (n:IsoMergeNative) REQUIRE n.k IS UNIQUE');
    SELECT public.iso_merge_native_cypher('UNWIND [1, 2, 3] AS i CREATE (:IsoMergeNative <k: i, v: i * 10>)');
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    DELETE FROM pdb_store_node_indexes WHERE owning_constraint = 'iso_merge_native_k';
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoMergeNative';
    DELETE FROM pdb_declared_constraints WHERE constraint_name = 'iso_merge_native_k';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoMergeNative';
    DROP FUNCTION public.iso_merge_native_cypher(text);
    DROP FUNCTION public.iso_merge_native(int);
}

session s1
# The tester keeps its connections from one permutation to the next.
setup            { RESET plexaridb.merge_match_native; RESET plexaridb.merge_lock_read_row; }
step s1_off      { SET plexaridb.merge_match_native = off; }
step s1_readoff  { SET plexaridb.merge_lock_read_row = off; }
step s1_set      { SELECT public.iso_merge_native_cypher('MATCH (n:IsoMergeNative <k: 2>) SET n.v = 22'); }
step s1_begin    { BEGIN; }
step s1_rr       { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) > 0 AS seen FROM pdb_nodes WHERE node_type = 'IsoMergeNative'; }
step s1_merge    { SELECT public.iso_merge_native(2); }
step s1_merge_new { SELECT public.iso_merge_native(30); }
step s1_commit   { COMMIT; }
step s1_count_new { SELECT count(*) AS on_key_30 FROM pdb_nodes WHERE node_type = 'IsoMergeNative' AND properties @> jsonb_build_object('k', 30); }
step s1_count    { SELECT count(*) AS on_key_2 FROM pdb_nodes WHERE node_type = 'IsoMergeNative' AND properties @> jsonb_build_object('k', 2); }

session s2
step s2_begin    { BEGIN; }
step s2_delete   { SELECT public.iso_merge_native_cypher('MATCH (n:IsoMergeNative <k: 2>) DELETE n'); }
step s2_move     { SELECT public.iso_merge_native_cypher('MATCH (n:IsoMergeNative <k: 2>) SET n.k = 20'); }
step s2_other    { SELECT public.iso_merge_native_cypher('MATCH (n:IsoMergeNative <k: 2>) SET n.v = 21'); }
step s2_merge    { SELECT public.iso_merge_native(2); }
step s2_merge_new { SELECT public.iso_merge_native(30); }
step s2_commit   { COMMIT; }
step s2_rollback { ROLLBACK; }

# Nobody else: the node is matched, by the match itself, then by the statement.
permutation s1_merge
permutation s1_off s1_merge

# The node deleted by an open transaction: the MERGE waits, and creates once the delete commits.
permutation s2_begin s2_delete s1_begin s1_merge s2_commit s1_commit s1_count
permutation s1_off s2_begin s2_delete s1_begin s1_merge s2_commit s1_commit s1_count

# The delete rolled back: the node as it was.
permutation s2_begin s2_delete s1_begin s1_merge s2_rollback s1_commit s1_count
permutation s1_off s2_begin s2_delete s1_begin s1_merge s2_rollback s1_commit s1_count

# The node moved off the key: its committed version no longer matches, so the MERGE creates.
permutation s2_begin s2_move s1_begin s1_merge s2_commit s1_commit s1_count
permutation s1_off s2_begin s2_move s1_begin s1_merge s2_commit s1_commit s1_count

# Another property changed: matched, with the committed value.
permutation s2_begin s2_other s1_begin s1_merge s2_commit s1_commit s1_count
permutation s1_off s2_begin s2_other s1_begin s1_merge s2_commit s1_commit s1_count

# A transaction snapshot older than the committed change fails to serialize,
# whether it waited for the writer or came after it.
permutation s1_rr s2_begin s2_other s1_merge s2_commit s1_commit
permutation s1_off s1_rr s2_begin s2_other s1_merge s2_commit s1_commit
permutation s1_rr s2_delete s1_merge s1_commit
permutation s1_off s1_rr s2_delete s1_merge s1_commit
permutation s1_rr s2_other s1_merge s1_commit
permutation s1_off s1_rr s2_other s1_merge s1_commit

# Two MERGEs on one key: the second waits for the first, then both hold the
# one node; on a key nobody holds, the second finds what the first created.
permutation s2_begin s2_merge s1_begin s1_merge s2_commit s1_commit s1_count
permutation s1_off s2_begin s2_merge s1_begin s1_merge s2_commit s1_commit s1_count
permutation s2_begin s2_merge_new s1_begin s1_merge_new s2_commit s1_commit s1_count_new
permutation s1_off s2_begin s2_merge_new s1_begin s1_merge_new s2_commit s1_commit s1_count_new

# The lock reading the row again (merge_lock_read_row off): the same answers.
permutation s1_readoff s1_merge
permutation s1_readoff s2_begin s2_delete s1_begin s1_merge s2_commit s1_commit s1_count
permutation s1_readoff s2_begin s2_delete s1_begin s1_merge s2_rollback s1_commit s1_count
permutation s1_readoff s2_begin s2_move s1_begin s1_merge s2_commit s1_commit s1_count
permutation s1_readoff s2_begin s2_other s1_begin s1_merge s2_commit s1_commit s1_count
permutation s1_readoff s1_rr s2_begin s2_other s1_merge s2_commit s1_commit
permutation s1_readoff s1_rr s2_delete s1_merge s1_commit
permutation s1_readoff s2_begin s2_merge s1_begin s1_merge s2_commit s1_commit s1_count

# A node this transaction changed before its MERGE: matched with its new value, each way.
permutation s1_begin s1_set s1_merge s1_commit s1_count
permutation s1_readoff s1_begin s1_set s1_merge s1_commit s1_count
