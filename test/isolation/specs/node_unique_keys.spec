# Isolation test: two writers of one unique key
#
# pdb_nodes carries no unique index, so a node uniqueness constraint's keys are in
# pdb_node_unique_keys, and its primary key is the arbiter: of two transactions
# writing one key the second waits for the first, and fails only if it commits.
# Each permutation is one order of commit and abort, then a read of what was kept.
# The constraint keeps its keys in the table (plexaridb.constraint_keys_in_store
# off when it is made); node_unique_keys_store runs the same orders with them in
# the store.
# The spec lexer ends a step at a closing brace, so iso_unique_cypher spells a Cypher
# map with angle brackets, and counts the rows that return a result or report a change
# (a write that changed nothing reports a stats row of zeros, which it skips).

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_store_node_indexes WHERE owning_constraint = 'iso_unique_key';
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoUnique';
    DELETE FROM pdb_declared_constraints WHERE constraint_name = 'iso_unique_key';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoUnique';
    CREATE OR REPLACE FUNCTION public.iso_unique_cypher(q text) RETURNS bigint LANGUAGE sql AS
        'SELECT count(*) FROM pdb_cypher(translate($1, ''<>'', chr(123) || chr(125))) r
          WHERE NOT (r ? ''_mutation_stats'' AND NOT EXISTS
                     (SELECT 1 FROM jsonb_each(r) e
                       WHERE e.key <> ''_mutation_stats'' AND e.value <> ''0''::jsonb))';
    -- A build of the store.  The janitor builds in this database on its own
    -- schedule, and a build that finds one in progress is skipped (it
    -- returns false), so this one tries again until its own build has run.
    CREATE OR REPLACE FUNCTION public.iso_unique_build() RETURNS boolean LANGUAGE plpgsql AS $f$
    BEGIN
        FOR i IN 1..600 LOOP
            IF pdb_graph_store_build() THEN
                RETURN true;
            END IF;
            PERFORM pg_sleep(0.1);
        END LOOP;
        RETURN false;
    END $f$;
    SET plexaridb.constraint_keys_in_store = off;
    SELECT public.iso_unique_cypher('CREATE CONSTRAINT iso_unique_key FOR (n:IsoUnique) REQUIRE n.k IS UNIQUE');
}

teardown
{
    -- The constraint's index and the column a build gave it: the spec shares its
    -- database with the others, whose builds would otherwise carry the column.
    DELETE FROM pdb_store_node_indexes WHERE owning_constraint = 'iso_unique_key';
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoUnique';
    DELETE FROM pdb_declared_constraints WHERE constraint_name = 'iso_unique_key';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoUnique';
    DROP FUNCTION public.iso_unique_cypher(text);
    DROP FUNCTION public.iso_unique_build();
}

session s1
step s1_begin    { BEGIN; }
step s1_create   { SELECT public.iso_unique_cypher('CREATE (:IsoUnique <k: 1, by: ''s1''>)'); }
step s1_merge    { SELECT public.iso_unique_cypher('MERGE (n:IsoUnique <k: 1>) ON CREATE SET n.by = ''s1'''); }
step s1_delete   { SELECT public.iso_unique_cypher('MATCH (n:IsoUnique <k: 1>) DETACH DELETE n'); }
step s1_commit   { COMMIT; }
step s1_rollback { ROLLBACK; }

session s2
step s2_begin    { BEGIN; }
step s2_create   { SELECT public.iso_unique_cypher('CREATE (:IsoUnique <k: 1, by: ''s2''>)'); }
step s2_merge    { SELECT public.iso_unique_cypher('MERGE (n:IsoUnique <k: 1, other: 2>) ON CREATE SET n.by = ''s2'''); }
step s2_merge_same { SELECT public.iso_unique_cypher('MERGE (n:IsoUnique <k: 1>) ON CREATE SET n.by = ''s2'''); }
step s2_merge_pairs
{
    SELECT public.iso_unique_cypher('MATCH (n:IsoUnique <k: 100>) RETURN n');
    SET LOCAL plexaridb.log_expand_sql = on;
    SET LOCAL client_min_messages = log;
    SELECT public.iso_unique_cypher('MERGE (n:IsoUnique <k: 1>) ON CREATE SET n.by = ''s2''');
}
step s2_commit   { COMMIT; }
step s2_rollback { ROLLBACK; }

# s3 runs at warning: a build that waits out the janitor's reports the
# skip as a notice, which would otherwise show in some runs and not others.
session s3
setup            { SET client_min_messages = warning; }
step s3_seed     { SELECT public.iso_unique_cypher('CREATE (:IsoUnique <k: 1, by: ''seed''>)'); }
step s3_seed_other { SELECT public.iso_unique_cypher('CREATE (:IsoUnique <k: 100, by: ''other''>)'); }
step s3_build    { SELECT public.iso_unique_build() AS built; }
step s3_read
{
    SELECT n.properties ->> 'by' AS held_by
      FROM pdb_nodes n WHERE n.node_type = 'IsoUnique' ORDER BY 1;
    SELECT count(*) AS keys FROM pdb_node_unique_keys WHERE constraint_name = 'iso_unique_key';
}

# The first commits: the second waits, then is refused.
permutation s1_begin s2_begin s1_create s2_create s1_commit s2_rollback s3_read
# The first aborts: the second waits, then writes the key.
permutation s1_begin s2_begin s1_create s2_create s1_rollback s2_commit s3_read
# A delete frees the key at its commit: the writer waits on it, then writes.
permutation s3_seed s1_begin s2_begin s1_delete s2_create s1_commit s2_commit s3_read
# An aborted delete keeps it: the writer waits on it, then is refused.
permutation s3_seed s1_begin s2_begin s1_delete s2_create s1_rollback s2_rollback s3_read
# Two MERGEs of different patterns and one key meet at the key, with no deadlock.
permutation s1_begin s2_begin s1_merge s2_merge s1_commit s2_rollback s3_read
# The same MERGE in two transactions: the second waits on the pattern's lock, then
# reads the key the first committed (through the constraint's keys) and matches it.
permutation s1_begin s2_begin s1_merge s2_merge_same s1_commit s2_commit s3_read
# The same, with the key in the store's index pairs: the second MERGE reads them under
# the snapshot it takes after the lock, where the first's node is committed and still
# in the delta (a touched node, read through the view).
permutation s3_seed_other s3_build s1_begin s2_begin s1_merge s2_merge_pairs s1_commit s2_commit s3_read
