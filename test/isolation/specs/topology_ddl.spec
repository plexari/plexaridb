# Isolation test: a source table of a topology graph dropped beside a read
#
# DROP TABLE ... CASCADE on a source takes it out of the graph in the same
# transaction (the sql_drop handler).  A read of the source's values holds
# the table's lock, so the drop waits for it and the read answers from the
# table it began with.  A read of the graph alone (a count) beside an open
# drop sees the whole source or none of it: all of its nodes before the drop
# commits, none after, and all again if it rolls back.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages TO warning;
    DROP TABLE IF EXISTS public.iso_td_pet;
    CREATE TABLE public.iso_td_pet (id INT PRIMARY KEY, name TEXT NOT NULL);
    INSERT INTO public.iso_td_pet VALUES (1, 'rex'), (2, 'tom');
}

setup
{
    SELECT nodes_synced FROM pdb_mapped_graph_create_topology('iso_td', 'public.iso_td_pet', ARRAY['id'], 'IsoTdPet', ARRAY['name']);
}

teardown
{
    SET client_min_messages TO warning;
    SELECT pdb_mapped_graph_drop('iso_td');
    DROP TABLE IF EXISTS public.iso_td_pet;
}

session s1
setup           { SET plexaridb.current_graph = 'iso_td'; }
step s1_begin   { BEGIN; }
step s1_values  { SELECT * FROM plexaridb.pdb_cypher('MATCH (n:IsoTdPet) RETURN n.name AS name ORDER BY name'); }
step s1_count   { SELECT * FROM plexaridb.pdb_cypher('MATCH (n:IsoTdPet) RETURN count(n) AS c'); }
step s1_commit  { COMMIT; }

session s2
setup           { SET client_min_messages TO warning; SET plexaridb.current_graph = 'iso_td'; }
step s2_begin   { BEGIN; }
step s2_drop    { DROP TABLE public.iso_td_pet CASCADE; }
step s2_commit  { COMMIT; }
step s2_abort   { ROLLBACK; }
step s2_count   { SELECT * FROM plexaridb.pdb_cypher('MATCH (n:IsoTdPet) RETURN count(n) AS c'); }
step s2_mapped  { SELECT count(*) AS mappings FROM plexaridb.pdb_mapped_graph_mappings WHERE graph_name = 'iso_td'; }

# The drop waits for the open read's lock; the read answered from the table.
permutation s1_begin s1_values s2_drop s1_commit s2_count s2_mapped
# A count beside an open drop: the whole source until it commits, then none.
permutation s2_begin s2_drop s1_count s2_commit s1_count s2_mapped
# A rolled-back drop leaves the source whole.
permutation s2_begin s2_drop s1_count s2_abort s1_count s2_mapped
