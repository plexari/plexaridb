# Isolation test: the graph catalog as every backend sees it
#
# A backend caches, from pdb_graphs, the current graph's id and whether
# the default graph is the only one (then no membership clause filters
# the default graph's reads).  Both caches hold for one transaction, and a
# write of pdb_graphs by any backend clears them where they are held (a
# statement trigger sends a relcache invalidation, taken before every cache
# hit).  A cache kept for the backend's life would count another backend's
# new graph's node in the default graph (2 where a fresh backend says 1),
# and would read a graph's old id after it was dropped and created again.
#
# Session a reads at READ COMMITTED, statement by statement and inside a
# transaction; session r at REPEATABLE READ, which keeps its snapshot's
# answer; session b writes the catalog: create, drop and create again,
# the bulk loader.  Every count here is the one a fresh backend gives: 1.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    SELECT count(pdb_drop_graph(graph_name)) FROM pdb_graphs WHERE graph_name LIKE 'g435%';
    DELETE FROM pdb_nodes WHERE node_type = 'F435';
    SELECT count(*) AS default_node FROM pdb_cypher('CREATE (:F435)');
}

teardown
{
    RESET plexaridb.current_graph;
    SELECT count(pdb_drop_graph(graph_name)) FROM pdb_graphs WHERE graph_name LIKE 'g435%';
    DELETE FROM pdb_nodes WHERE node_type = 'F435';
}

session a
step a_count    { SELECT pdb_cypher('MATCH (n:F435) RETURN count(n) AS c') AS a_count; }
step a_begin    { BEGIN ISOLATION LEVEL READ COMMITTED; }
step a_commit   { COMMIT; }
step a_named    { SET plexaridb.current_graph = 'g435'; }
step a_default  { RESET plexaridb.current_graph; }

session r
step r_begin    { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step r_count    { SELECT pdb_cypher('MATCH (n:F435) RETURN count(n) AS c') AS r_count; }
step r_commit   { COMMIT; }

session b
step b_create   {
    SELECT pdb_create_graph('g435') > 1 AS created;
    SET plexaridb.current_graph = 'g435';
    SELECT pdb_cypher('CREATE (:F435)') IS NOT NULL AS node_in_g435;
    RESET plexaridb.current_graph;
}
step b_recreate {
    SELECT pdb_drop_graph('g435') AS dropped;
    SELECT pdb_create_graph('g435') > 1 AS created_again;
    SET plexaridb.current_graph = 'g435';
    SELECT pdb_cypher('CREATE (:F435)') IS NOT NULL AS node_in_g435;
    RESET plexaridb.current_graph;
}
step b_drop     { SELECT pdb_drop_graph('g435') AS dropped; }
step b_bulk     {
    SELECT pdb_graph_bulk_load(
        'SELECT NULL::bigint AS edge_id, 935101::bigint AS from_node, 935101::bigint AS to_node, ''X435''::text AS edge_type, NULL::jsonb AS properties, NULL::real AS weight WHERE false',
        'SELECT 935101::bigint AS node_id, ARRAY[''F435''] AS node_labels, ''F435'' AS node_type, jsonb_build_object() AS properties, NULL::real[] AS vector_embedding',
        'g435bulk', 'append', false) ->> 'nodes_loaded' AS bulk_nodes;
}

# Another backend's graph and node, then a statement here.
permutation a_count b_create a_count
# Inside one READ COMMITTED transaction: the next statement sees the catalog.
permutation a_begin a_count b_create a_count a_commit a_count
# REPEATABLE READ keeps its snapshot's answer, and the next transaction
# reads the catalog as committed.
permutation r_begin r_count b_create r_count r_commit r_count
# The bulk loader creates its graph through pdb_graphs too.
permutation a_count b_bulk a_count
# A named graph dropped and created again: its new id, not the cached one.
permutation b_create a_named a_count b_recreate a_count a_default
# Drop as well as create.
permutation b_create a_count b_drop a_count
