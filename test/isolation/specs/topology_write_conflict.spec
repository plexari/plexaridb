# Isolation test: two Cypher writes to one topology node
#
# A topology graph's node keeps its values in its source row, so a Cypher SET
# is an UPDATE of that row.  Two sessions writing one node meet on the row's
# lock, as two UPDATEs do: the second waits for the first, then writes over
# what the first committed, and each returns what the source holds after its
# own write.  A rolled-back write leaves the row as it was.
#
# A CREATE inserts a source row, so two sessions creating one key meet on the
# source's unique index: the second waits, then fails when the first commits,
# or creates the node when the first rolls back, and either way the graph
# holds one node for the key.  A write to a node whose row another session
# deleted meets the delete, as an UPDATE would, and writes nothing.
#
# A step's text cannot hold a brace, so a map is built with chr(123) and
# chr(125).

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SET client_min_messages TO warning;
    DROP TABLE IF EXISTS public.iso_tw_people;
    CREATE TABLE public.iso_tw_people (id INT PRIMARY KEY, name TEXT NOT NULL, visits INT NOT NULL);
    INSERT INTO public.iso_tw_people VALUES (1, 'ann', 0);
}

setup
{
    SELECT nodes_synced FROM pdb_mapped_graph_create_topology('iso_tw', 'public.iso_tw_people', ARRAY['id'], 'IsoTw');
}

teardown
{
    SET client_min_messages TO warning;
    SELECT pdb_mapped_graph_drop('iso_tw');
    DROP TABLE IF EXISTS public.iso_tw_people;
}

session s1
setup          { SET plexaridb.current_graph = 'iso_tw'; }
step s1_begin  { BEGIN; }
step s1_set    { SELECT * FROM plexaridb.pdb_cypher('MATCH (n:IsoTw) SET n.visits = n.visits + 1 RETURN n.visits AS visits'); }
step s1_create { SELECT * FROM plexaridb.pdb_cypher('CREATE (n:IsoTw ' || chr(123) || 'id: 2, name: ''cy'', visits: 1' || chr(125) || ') RETURN n.name AS name'); }
step s1_delete { SELECT * FROM plexaridb.pdb_cypher('MATCH (n:IsoTw) WHERE n.name = ''ann'' DETACH DELETE n'); }
step s1_commit { COMMIT; }
step s1_abort  { ROLLBACK; }

session s2
setup          { SET plexaridb.current_graph = 'iso_tw'; }
step s2_set    { SELECT * FROM plexaridb.pdb_cypher('MATCH (n:IsoTw) SET n.visits = 10, n.name = ''bea'' RETURN n.visits AS visits, n.name AS name'); }
step s2_create { SELECT * FROM plexaridb.pdb_cypher('CREATE (n:IsoTw ' || chr(123) || 'id: 2, name: ''dee'', visits: 2' || chr(125) || ') RETURN n.name AS name'); }
step s2_read   { SELECT name, visits FROM public.iso_tw_people ORDER BY id; }
step s2_nodes  { SELECT * FROM plexaridb.pdb_cypher('MATCH (n:IsoTw) RETURN n.name AS name ORDER BY name'); }

# s2 waits on s1's row lock, then writes over the committed row.
permutation s1_begin s1_set s2_set s1_commit s2_read
# s1 rolls back: s2 writes over the row as it was.
permutation s1_begin s1_set s2_set s1_abort s2_read
# Two creates of one key: the second fails once the first commits.
permutation s1_begin s1_create s2_create s1_commit s2_read s2_nodes
# The first rolls back: the second creates the node.
permutation s1_begin s1_create s2_create s1_abort s2_read s2_nodes
# A write to a node whose row is being deleted waits, then finds it gone.
permutation s1_begin s1_delete s2_set s1_commit s2_read s2_nodes
