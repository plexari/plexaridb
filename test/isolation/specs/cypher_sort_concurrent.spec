# Isolation test for concurrent Cypher ORDER BY queries
# Verifies that concurrent sort operations don't interfere with each other.
# Each sort keeps its comparison context on its own stack, not in a global.
# A session's uncommitted nodes are sorted by that session only.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'SORT_TEST';
    DELETE FROM pdb_nodes WHERE node_type = 'SortIso';
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'SORT_TEST';
    DELETE FROM pdb_nodes WHERE node_type = 'SortIso';
}

# Session 1: Creates nodes and sorts ASC
session s1
step s1_begin { BEGIN; }
step s1_commit { COMMIT; }
step s1_create {
    SELECT * FROM pdb_cypher('CREATE (n:SortIso) SET n.name = "A1"');
    SELECT * FROM pdb_cypher('CREATE (n:SortIso) SET n.name = "A2"');
    SELECT * FROM pdb_cypher('CREATE (n:SortIso) SET n.name = "A3"');
}

step s1_sort_asc {
    SELECT * FROM pdb_cypher(
        'MATCH (n:SortIso) WHERE n.name STARTS WITH "A" RETURN n.name AS name ORDER BY name ASC'
    );
}

# Session 2: Creates nodes and sorts DESC
session s2
step s2_create {
    SELECT * FROM pdb_cypher('CREATE (n:SortIso) SET n.name = "B3"');
    SELECT * FROM pdb_cypher('CREATE (n:SortIso) SET n.name = "B2"');
    SELECT * FROM pdb_cypher('CREATE (n:SortIso) SET n.name = "B1"');
}

step s2_sort_all {
    SELECT * FROM pdb_cypher(
        'MATCH (n:SortIso) RETURN n.name AS name ORDER BY name'
    );
}
step s2_sort_desc {
    SELECT * FROM pdb_cypher(
        'MATCH (n:SortIso) WHERE n.name STARTS WITH "B" RETURN n.name AS name ORDER BY name DESC'
    );
}

# Create nodes then sort in different directions.
permutation s1_create s2_create s1_sort_asc s2_sort_desc

# s1 creates and sorts inside an open transaction while s2 creates and
# sorts: s2 sorts only its own and committed nodes until s1 commits.
permutation s1_begin s1_create s1_sort_asc s2_create s2_sort_desc s2_sort_all s1_commit s2_sort_all
