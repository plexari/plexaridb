# Isolation test: an UNWIND MERGE ... SET run as passes answers a concurrent
# writer as the per-row path does
#
# UNWIND rows MERGE (n:L {k: r.k}) SET n.name = r.v, every key naming one node
# under a uniqueness constraint on L.k, runs as passes over the batch
# (plexaridb.merge_batch_operator): the MERGE's pattern locks for the batch,
# the keys looked up under one snapshot, the nodes written as store versions
# under their locks.  A node another transaction changed or deleted and
# committed meanwhile is rechecked under its lock: the batch writes nothing
# and runs a row at a time, which keeps the other writer's change (or
# creates the deleted node again), and a transaction snapshot older than the
# change fails to serialize.  Two batches over the same keys serialize on
# the MERGE's pattern locks.  A batch whose keys include ones no node holds
# creates their nodes; another transaction creating one of them first makes
# the batch wait on the pattern lock and then find it, and a transaction
# snapshot that cannot see a committed create is refused.  Each batch prints
# whether the operator ran it;
# the cases run with the switch on and off.  The spec lexer ends a step at a
# closing brace, so a Cypher map is spelled with angle brackets.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoMbo';
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoMbo';
    CREATE OR REPLACE FUNCTION public.iso_mbo_cypher(q text) RETURNS bigint LANGUAGE sql AS
        'SELECT count(*) FROM pdb_cypher(translate($1, ''<>'', chr(123) || chr(125)))';
    -- The load over the three nodes, its values tagged: did the operator run it?
    CREATE OR REPLACE FUNCTION public.iso_mbo(tag text) RETURNS bool LANGUAGE plpgsql AS $f$
    DECLARE
        c0  bigint := (pdb_expand_cache_stats() ->> 'merge_batch_operator')::bigint;
    BEGIN
        PERFORM public.iso_mbo_cypher(format(
            'UNWIND [<k: 1, v: ''%1$s-1''>, <k: 2, v: ''%1$s-2''>, <k: 3, v: ''%1$s-3''>] AS r '
            'MERGE (n:IsoMbo <k: r.k>) SET n.name = r.v', tag));
        RETURN (pdb_expand_cache_stats() ->> 'merge_batch_operator')::bigint > c0;
    END $f$;
    -- A load with keys no node holds (4 and 5) beside a held one.
    CREATE OR REPLACE FUNCTION public.iso_mbo_new(tag text) RETURNS bool LANGUAGE plpgsql AS $f$
    DECLARE
        c0  bigint := (pdb_expand_cache_stats() ->> 'merge_batch_operator')::bigint;
    BEGIN
        PERFORM public.iso_mbo_cypher(format(
            'UNWIND [<k: 1, v: ''%1$s-1''>, <k: 4, v: ''%1$s-4''>, <k: 5, v: ''%1$s-5''>] AS r '
            'MERGE (n:IsoMbo <k: r.k>) SET n.name = r.v', tag));
        RETURN (pdb_expand_cache_stats() ->> 'merge_batch_operator')::bigint > c0;
    END $f$;
}
setup
{
    SELECT pdb_cypher('CREATE CONSTRAINT iso_mbo_k FOR (n:IsoMbo) REQUIRE n.k IS UNIQUE') ->> 'status' AS created;
}
setup
{
    SELECT public.iso_mbo_cypher('UNWIND [1, 2, 3] AS i CREATE (:IsoMbo <k: i, v: i * 10>)');
    -- This database captures changes, a trigger whose log a version would
    -- skip: off for this spec only (the teardown turns it on again; specs
    -- run one at a time).
    DO $d$ BEGIN
        IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_cdc_node_update_trigger') THEN
            EXECUTE 'ALTER TABLE pdb_nodes DISABLE TRIGGER pdb_cdc_node_update_trigger';
        END IF;
    END $d$;
}
setup
{
    -- Its own transaction: a build takes in committed writes only.
    SELECT pdb_graph_store_build() IS NOT NULL AS built;
}

teardown
{
    DO $d$ BEGIN
        IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'pdb_cdc_node_update_trigger') THEN
            EXECUTE 'ALTER TABLE pdb_nodes ENABLE TRIGGER pdb_cdc_node_update_trigger';
        END IF;
    END $d$;
    SELECT pdb_cypher('DROP CONSTRAINT iso_mbo_k') ->> 'status' AS dropped;
    -- The constraint's key column stays registered past the drop.
    DELETE FROM pdb_store_node_columns WHERE node_type = 'IsoMbo';
    DELETE FROM pdb_nodes WHERE node_type = 'IsoMbo';
    DROP FUNCTION public.iso_mbo_cypher(text);
    DROP FUNCTION public.iso_mbo(text);
    DROP FUNCTION public.iso_mbo_new(text);
}

session s1
setup            { RESET plexaridb.merge_batch_operator; }
step s1_off      { SET plexaridb.merge_batch_operator = off; }
step s1_begin    { BEGIN; }
step s1_rr       { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) > 0 AS seen FROM pdb_nodes WHERE node_type = 'IsoMbo'; }
step s1_load     { SELECT public.iso_mbo('s1') AS operator; }
step s1_new      { SELECT public.iso_mbo_new('s1') AS operator; }
step s1_commit   { COMMIT; }
step s1_read     { SELECT properties ->> 'k' AS k, properties ->> 'name' AS name, properties ->> 'other' AS other FROM pdb_nodes WHERE node_type = 'IsoMbo' ORDER BY (properties ->> 'k')::int, node_id; }

session s2
setup            { RESET plexaridb.merge_batch_operator; }
step s2_begin    { BEGIN; }
step s2_other    { SELECT public.iso_mbo_cypher('MATCH (n:IsoMbo <k: 2>) SET n.other = 21'); }
step s2_delete   { SELECT public.iso_mbo_cypher('MATCH (n:IsoMbo <k: 2>) DETACH DELETE n'); }
step s2_load     { SELECT public.iso_mbo('s2') AS operator; }
step s2_new      { SELECT public.iso_mbo_new('s2') AS operator; }
step s2_one      { SELECT public.iso_mbo_cypher('MERGE (n:IsoMbo <k: 4>) SET n.name = ''s2-one'''); }
step s2_commit   { COMMIT; }

# Nobody else: the operator, then a row at a time.
permutation s1_begin s1_load s1_commit s1_read
permutation s1_off s1_begin s1_load s1_commit s1_read

# Another transaction changed a node and holds it: the batch waits for it,
# and once it commits runs a row at a time, which keeps its change.
permutation s2_begin s2_other s1_begin s1_load s2_commit s1_commit s1_read
permutation s1_off s2_begin s2_other s1_begin s1_load s2_commit s1_commit s1_read

# Another transaction deleted a node: the batch waits, then the row whose
# node is gone creates it again.
permutation s2_begin s2_delete s1_begin s1_load s2_commit s1_commit s1_read
permutation s1_off s2_begin s2_delete s1_begin s1_load s2_commit s1_commit s1_read

# A transaction snapshot older than the committed change fails to serialize.
permutation s1_rr s2_other s1_load s1_commit
permutation s1_off s1_rr s2_other s1_load s1_commit

# Two batches over the same keys: the second waits on the MERGE's pattern
# locks, then writes over the first.
permutation s1_begin s1_load s2_begin s2_load s1_commit s2_commit s1_read

# Two batches creating the same keys: the second waits on the pattern locks,
# then finds the first's nodes and writes over them; one node a key.
permutation s1_begin s1_new s2_begin s2_new s1_commit s2_commit s1_read
permutation s1_off s1_begin s1_new s2_begin s2_new s1_commit s2_commit s1_read

# A single MERGE creating one of the batch's keys: the batch waits for it,
# then writes the node it created and creates the other.
permutation s2_begin s2_one s1_begin s1_new s2_commit s1_commit s1_read
permutation s1_off s2_begin s2_one s1_begin s1_new s2_commit s1_commit s1_read

# A transaction snapshot that cannot see another's committed create is
# refused, not given a second node.
permutation s1_rr s2_one s1_new s1_commit s1_read
permutation s1_off s1_rr s2_one s1_new s1_commit s1_read
