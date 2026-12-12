# Isolation test: two writers of one unique key, the keys in the graph store
#
# A uniqueness constraint whose keys live in the store (keys_in_store) writes no
# key table: a write claims each key it gives a node.  The claim marks the exact
# key, so a second writer of it waits for the first and then finds it held or
# free, as a unique index's check waits; a key a node gives up is marked too, so a
# writer of it waits on the deleter.  A transaction keeps 256 marks; past them two
# writers stage one key unseen by each other, and the commit's check over the node
# writes published beside it refuses whichever commits second.  The permutations
# repeat node_unique_keys.spec's orders, then add a savepoint, a REPEATABLE READ
# writer, and claims past the marks.  iso_store_cypher spells a Cypher map with angle brackets (the spec
# lexer ends a step at a closing brace) and counts the rows that report a change.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_store_node_indexes WHERE owning_constraint = 'iso_store_key';
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoStoreKey';
    DELETE FROM pdb_declared_constraints WHERE constraint_name = 'iso_store_key';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoStoreKey';
    CREATE OR REPLACE FUNCTION public.iso_store_cypher(q text) RETURNS bigint LANGUAGE sql AS
        'SELECT count(*) FROM pdb_cypher(translate($1, ''<>'', chr(123) || chr(125))) r
          WHERE NOT (r ? ''_mutation_stats'' AND NOT EXISTS
                     (SELECT 1 FROM jsonb_each(r) e
                       WHERE e.key <> ''_mutation_stats'' AND e.value <> ''0''::jsonb))';
    SET plexaridb.constraint_keys_in_store = on;
    SELECT public.iso_store_cypher('CREATE CONSTRAINT iso_store_key FOR (n:IsoStoreKey) REQUIRE n.k IS UNIQUE');
}

teardown
{
    DELETE FROM pdb_store_node_indexes WHERE owning_constraint = 'iso_store_key';
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoStoreKey';
    DELETE FROM pdb_declared_constraints WHERE constraint_name = 'iso_store_key';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoStoreKey';
    DROP FUNCTION public.iso_store_cypher(text);
}

session s1
step s1_begin    { BEGIN; }
step s1_rr       { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) AS seen FROM pdb_nodes WHERE node_type = 'IsoStoreKey'; }
step s1_create   { SELECT public.iso_store_cypher('CREATE (:IsoStoreKey <k: 1, by: ''s1''>)'); }
step s1_merge    { SELECT public.iso_store_cypher('MERGE (n:IsoStoreKey <k: 1>) ON CREATE SET n.by = ''s1'''); }
step s1_delete   { SELECT public.iso_store_cypher('MATCH (n:IsoStoreKey <k: 1>) DETACH DELETE n'); }
step s1_save     { SAVEPOINT p; }
step s1_undo     { ROLLBACK TO SAVEPOINT p; }
step s1_many     { SELECT public.iso_store_cypher('UNWIND range(1000, 1299) AS i CREATE (:IsoStoreKey <k: i, by: ''s1''>)'); }
step s1_stmt     { SET LOCAL plexaridb.create_node_batch_direct = off; }
step s1_commit   { COMMIT; }
step s1_rollback { ROLLBACK; }

session s2
step s2_begin    { BEGIN; }
step s2_create   { SELECT public.iso_store_cypher('CREATE (:IsoStoreKey <k: 1, by: ''s2''>)'); }
step s2_merge    { SELECT public.iso_store_cypher('MERGE (n:IsoStoreKey <k: 1, other: 2>) ON CREATE SET n.by = ''s2'''); }
step s2_merge_same { SELECT public.iso_store_cypher('MERGE (n:IsoStoreKey <k: 1>) ON CREATE SET n.by = ''s2'''); }
step s2_last     { SELECT public.iso_store_cypher('CREATE (:IsoStoreKey <k: 1299, by: ''s2''>)'); }
step s2_many     { SELECT public.iso_store_cypher('UNWIND range(2000, 2299) AS i CREATE (:IsoStoreKey <k: i, by: ''s2''>)'); }
step s2_stmt     { SET LOCAL plexaridb.create_node_batch_direct = off; }
step s2_table    { SET LOCAL plexaridb.constraint_keys_in_store = off; SELECT public.iso_store_cypher('CREATE (:IsoStoreKey <k: 1, by: ''s2''>)'); }
step s2_commit   { COMMIT; }
step s2_rollback { ROLLBACK; }

session s3
step s3_seed     { SELECT public.iso_store_cypher('CREATE (:IsoStoreKey <k: 1, by: ''seed''>)'); }
step s3_read
{
    SELECT n.properties ->> 'by' AS held_by, count(*) AS nodes
      FROM pdb_nodes n WHERE n.node_type = 'IsoStoreKey' GROUP BY 1 ORDER BY 1;
    SELECT keys_in_store, (SELECT count(*) FROM pdb_node_unique_keys
                            WHERE constraint_name = 'iso_store_key') AS table_keys
      FROM pdb_declared_constraints WHERE constraint_name = 'iso_store_key';
}

# The first commits: the second waits on the key's mark, then is refused.
permutation s1_begin s2_begin s1_create s2_create s1_commit s2_rollback s3_read
# The first aborts: the second waits, then takes the key.
permutation s1_begin s2_begin s1_create s2_create s1_rollback s2_commit s3_read
# A delete frees the key at its commit: the writer waits on it, then writes.
permutation s3_seed s1_begin s2_begin s1_delete s2_create s1_commit s2_commit s3_read
# An aborted delete keeps it: the writer waits on it, then is refused.
permutation s3_seed s1_begin s2_begin s1_delete s2_create s1_rollback s2_rollback s3_read
# Two MERGEs of different patterns and one key meet at the key, with no deadlock.
permutation s1_begin s2_begin s1_merge s2_merge s1_commit s2_rollback s3_read
# The same MERGE in two transactions: the second waits on the pattern's lock, then
# matches the node the first committed.
permutation s1_begin s2_begin s1_merge s2_merge_same s1_commit s2_commit s3_read
# A savepoint rolled back holds no key: its mark goes with it, and the other
# writer takes the key without waiting.
permutation s1_begin s1_save s1_create s1_undo s2_create s1_commit s3_read
# A REPEATABLE READ writer older than the key's commit is refused: the claim
# reads the latest committed state, not the writer's snapshot.
permutation s1_rr s3_seed s1_create s1_rollback s3_read
# Past the 256 marks: the last of s1's keys is unmarked, so s2 stages it unseen.
# Whichever commits second refuses, at its commit.
permutation s1_begin s2_begin s1_many s2_last s1_commit s2_commit s3_read
permutation s1_begin s2_begin s1_many s2_last s2_commit s1_commit s3_read
# Past its own 256 marks a writer still waits on a key another holds marked: then
# is refused, or takes the key when the holder rolls back.
permutation s1_begin s2_begin s2_many s1_create s2_create s1_commit s2_rollback s3_read
permutation s1_begin s2_begin s2_many s1_create s2_create s1_rollback s2_commit s3_read
# The batches above are written directly (plexaridb.create_node_batch_direct on);
# written by the INSERT statement instead (the switch off), they meet the same
# waits and refusals.
permutation s1_begin s1_stmt s2_begin s1_many s2_last s1_commit s2_commit s3_read
permutation s1_begin s2_begin s2_stmt s2_many s1_create s2_create s1_commit s2_rollback s3_read
permutation s1_begin s2_begin s2_stmt s2_many s1_create s2_create s1_rollback s2_commit s3_read
# Where the keys live is the constraint's: a session with the switch off writes
# to the store all the same, and is refused the key held there.
permutation s3_seed s2_begin s2_table s2_rollback s3_read
