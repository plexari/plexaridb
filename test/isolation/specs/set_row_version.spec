# Isolation test: a SET over many rows written as store versions answers a
# concurrent writer as the UPDATE does
#
# A SET n.k = v over many rows of nodes in the store's base writes each node's
# properties as a store version (plexaridb.set_row_version) instead of one
# UPDATE of the node table.  The UPDATE locks each node, and a node another
# transaction changed and committed meanwhile is updated from its committed
# version under READ COMMITTED and fails to serialize under a transaction
# snapshot.  The versions take each node's lock first and, for a node changed
# since the statement's snapshot, write nothing and leave the batch to the
# UPDATE: so the other writer's change is kept, not overwritten, and a
# transaction snapshot still fails.  Each SET prints how many nodes it wrote
# as versions; every case runs with the switch on and off.  The spec lexer
# ends a step at a closing brace, so a Cypher map is spelled with angle
# brackets.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_nodes WHERE node_type = 'IsoSetVer';
    CREATE OR REPLACE FUNCTION public.iso_setver_cypher(q text) RETURNS bigint LANGUAGE sql AS
        'SELECT count(*) FROM pdb_cypher(translate($1, ''<>'', chr(123) || chr(125)))';
    -- The batch SET over the three nodes: the nodes written as versions.
    CREATE OR REPLACE FUNCTION public.iso_setver() RETURNS bigint LANGUAGE plpgsql AS $f$
    DECLARE
        c0  bigint := (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint;
    BEGIN
        PERFORM public.iso_setver_cypher(
            'UNWIND [1, 2, 3] AS k MATCH (n:IsoSetVer <k: k>) SET n.name = ''s1-'' + toString(k)');
        RETURN (pdb_expand_cache_stats() ->> 'set_row_versions')::bigint - c0;
    END $f$;
    SELECT public.iso_setver_cypher('UNWIND [1, 2, 3] AS i CREATE (:IsoSetVer <k: i, v: i * 10>)');
    -- This database captures changes, a trigger whose log a version would
    -- skip, so the batch would run the UPDATE: off for this spec only (the
    -- teardown turns it on again; specs run one at a time).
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
    DELETE FROM pdb_nodes WHERE node_type = 'IsoSetVer';
    DROP FUNCTION public.iso_setver_cypher(text);
    DROP FUNCTION public.iso_setver();
}

session s1
setup            { RESET plexaridb.set_row_version; }
step s1_off      { SET plexaridb.set_row_version = off; }
step s1_begin    { BEGIN; }
step s1_rr       { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) > 0 AS seen FROM pdb_nodes WHERE node_type = 'IsoSetVer'; }
step s1_set      { SELECT public.iso_setver() > 0 AS as_versions; }
step s1_commit   { COMMIT; }
step s1_read     { SELECT properties ->> 'name' AS name, properties ->> 'other' AS other FROM pdb_nodes WHERE node_type = 'IsoSetVer' ORDER BY (properties ->> 'k')::int; }

session s2
step s2_begin    { BEGIN; }
step s2_other    { SELECT public.iso_setver_cypher('MATCH (n:IsoSetVer <k: 2>) SET n.other = 21'); }
step s2_commit   { COMMIT; }

# Nobody else: the three nodes written as versions, then by the UPDATE.
permutation s1_begin s1_set s1_commit s1_read
permutation s1_off s1_begin s1_set s1_commit s1_read

# Another transaction changed a node and holds it: the SET waits for it, and
# once it commits the batch is the UPDATE's, which keeps its change.
permutation s2_begin s2_other s1_begin s1_set s2_commit s1_commit s1_read
permutation s1_off s2_begin s2_other s1_begin s1_set s2_commit s1_commit s1_read

# A transaction snapshot older than the committed change fails to serialize.
permutation s1_rr s2_other s1_set s1_commit
permutation s1_off s1_rr s2_other s1_set s1_commit
