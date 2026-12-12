# Isolation test: a key read through a uniqueness constraint's keys
#
# A key read with the store's key section off finds its node through the
# constraint's keys, and the scan drops its property test for the ids they give.
# So the keys must agree with the reader's snapshot: a REPEATABLE READ reader older
# than a CREATE CONSTRAINT reads the label as before (the constraint's row is not in
# its snapshot), a reader older than a committed key change still finds the old value,
# and a key changed by an open transaction is the old one to every other reader.
# Both constraints keep their keys in the table (plexaridb.constraint_keys_in_store
# off when they are made).  Each read prints its rows and whether the keys
# answered, then reads again with the section on (the store answers from its
# delta, no build being here) and prints the store's rows only where they
# differ.  The spec lexer ends a step at a closing brace, so iso_keys_read
# spells a Cypher map with angle brackets.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_store_node_indexes WHERE owning_constraint IN ('iso_keys_a', 'iso_keys_b');
    DELETE FROM pdb_store_node_columns WHERE node_type IN ('IsoKeysA', 'IsoKeysB');
    DELETE FROM pdb_declared_constraints WHERE constraint_name IN ('iso_keys_a', 'iso_keys_b');
    DELETE FROM pdb_nodes WHERE node_type IN ('IsoKeysA', 'IsoKeysB');
    CREATE OR REPLACE FUNCTION public.iso_keys_cypher(q text) RETURNS bigint LANGUAGE sql AS
        'SELECT count(*) FROM pdb_cypher(translate($1, ''<>'', chr(123) || chr(125)))';
    CREATE OR REPLACE FUNCTION public.iso_keys_read(q text) RETURNS text LANGUAGE plpgsql AS $f$
    DECLARE
        c0  bigint;
        r   text;
        k   text;
        rs  text;
    BEGIN
        PERFORM set_config('plexaridb.store_key_section', 'off', true);
        c0 := pdb_constraint_key_lookups();
        SELECT coalesce(string_agg(p.r ->> 'v', ',' ORDER BY p.r ->> 'v'), '-') INTO r
          FROM pdb_cypher(translate(q, '<>', chr(123) || chr(125))) AS p(r);
        k := CASE WHEN pdb_constraint_key_lookups() > c0 THEN ' (keys)' ELSE ' (scan)' END;
        PERFORM set_config('plexaridb.store_key_section', 'on', true);
        SELECT coalesce(string_agg(p.r ->> 'v', ',' ORDER BY p.r ->> 'v'), '-') INTO rs
          FROM pdb_cypher(translate(q, '<>', chr(123) || chr(125))) AS p(r);
        RETURN r || k || CASE WHEN rs = r THEN '' ELSE ' store: ' || rs END;
    END $f$;
    SELECT public.iso_keys_cypher('UNWIND [1, 2, 3] AS i CREATE (:IsoKeysA <id: i, v: i>)');
    SET plexaridb.constraint_keys_in_store = off;
    SELECT public.iso_keys_cypher('CREATE CONSTRAINT iso_keys_b FOR (n:IsoKeysB) REQUIRE n.id IS UNIQUE');
    SELECT public.iso_keys_cypher('UNWIND [1, 2, 3] AS i CREATE (:IsoKeysB <id: i, v: i>)');
}

teardown
{
    DELETE FROM pdb_store_node_indexes WHERE owning_constraint IN ('iso_keys_a', 'iso_keys_b');
    DELETE FROM pdb_store_node_columns WHERE node_type IN ('IsoKeysA', 'IsoKeysB');
    DELETE FROM pdb_declared_constraints WHERE constraint_name IN ('iso_keys_a', 'iso_keys_b');
    DELETE FROM pdb_nodes WHERE node_type IN ('IsoKeysA', 'IsoKeysB');
    DROP FUNCTION public.iso_keys_cypher(text);
    DROP FUNCTION public.iso_keys_read(text);
}

session s1
step s1_rr        { BEGIN ISOLATION LEVEL REPEATABLE READ; SELECT count(*) > 0 AS seen FROM pdb_declared_constraints; }
step s1_read_a2   { SELECT public.iso_keys_read('MATCH (n:IsoKeysA <id: 2>) RETURN n.v AS v'); }
step s1_read_b2   { SELECT public.iso_keys_read('MATCH (n:IsoKeysB <id: 2>) RETURN n.v AS v'); }
step s1_read_b20  { SELECT public.iso_keys_read('MATCH (n:IsoKeysB <id: 20>) RETURN n.v AS v'); }
step s1_commit    { COMMIT; }

session s2
setup { SET plexaridb.constraint_keys_in_store = off; }
step s2_constraint { SELECT public.iso_keys_cypher('CREATE CONSTRAINT iso_keys_a FOR (n:IsoKeysA) REQUIRE n.id IS UNIQUE'); }
step s2_begin      { BEGIN; }
step s2_set_key    { SELECT public.iso_keys_cypher('MATCH (n:IsoKeysB <id: 2>) SET n.id = 20'); }
step s2_commit     { COMMIT; }

# A REPEATABLE READ reader older than the constraint: the label's scan, the node found.
permutation s1_rr s2_constraint s1_read_a2 s1_commit s1_read_a2

# A REPEATABLE READ reader older than a committed key change keeps the old value.
permutation s1_rr s2_set_key s1_read_b2 s1_read_b20 s1_commit s1_read_b2 s1_read_b20

# A key changed by an open transaction: the old value to a READ COMMITTED reader
# until the change commits.
permutation s2_begin s2_set_key s1_read_b2 s1_read_b20 s2_commit s1_read_b2 s1_read_b20
