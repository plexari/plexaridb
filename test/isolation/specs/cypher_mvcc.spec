# Isolation test for MVCC read consistency through Cypher queries
# Verifies that concurrent reads see snapshot-consistent data,
# and writes from one session are properly isolated until committed.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'MVCC_LINK';
    DELETE FROM pdb_nodes WHERE node_type = 'MvccIso';
    SELECT pdb_create_node(9001, 'MvccIso', jsonb_build_object('name', 'seed1'));
    SELECT pdb_create_node(9002, 'MvccIso', jsonb_build_object('name', 'seed2'));
    SELECT pdb_create_node(9003, 'MvccIso', jsonb_build_object('name', 'seed3'));
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'MVCC_LINK';
    DELETE FROM pdb_nodes WHERE node_type = 'MvccIso';
}

# Session 1: Reads and writes
session s1
step s1_begin { BEGIN; }
step s1_commit { COMMIT; }
step s1_read_count {
    SELECT * FROM pdb_cypher(
        'MATCH (n:MvccIso) RETURN count(n) AS total'
    );
}

step s1_add_node {
    SELECT * FROM pdb_cypher('CREATE (n:MvccIso) SET n.name = "added_by_s1"');
}

step s1_sql_add_node {
    INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (9004, 'MvccIso', ARRAY['MvccIso']);
}

step s1_sql_count { SELECT count(*) FROM pdb_nodes WHERE node_type = 'MvccIso'; }

step s1_add_edge {
    SELECT * FROM pdb_cypher(
        'MATCH (a:MvccIso), (b:MvccIso) WHERE a.name = "seed1" AND b.name = "seed2" CREATE (a)-[:MVCC_LINK]->(b)'
    );
}

# Session 2: Concurrent reads
session s2
step s2_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s2_commit { COMMIT; }
step s2_read_count {
    SELECT * FROM pdb_cypher(
        'MATCH (n:MvccIso) RETURN count(n) AS total'
    );
}

step s2_read_edges {
    SELECT * FROM pdb_cypher(
        'MATCH (a:MvccIso)-[r:MVCC_LINK]->(b:MvccIso) RETURN count(r) AS edge_count'
    );
}

# Both see the same initial count.
permutation s1_read_count s2_read_count

# s1's node and edge, uncommitted, are seen by s1 only; s2 sees them once
# s1 commits.
permutation s1_begin s1_add_node s1_add_edge s1_read_count s2_read_count s2_read_edges s1_commit s2_read_count s2_read_edges

# In one transaction, Cypher reads the node SQL wrote and SQL the node
# Cypher wrote; s2 sees neither until the commit.
permutation s1_begin s1_sql_add_node s1_read_count s1_add_node s1_sql_count s1_read_count s2_read_count s1_commit s2_read_count

# A REPEATABLE READ snapshot in s2 keeps the count and edges it began with
# across s1's committed writes, and sees them once it starts again.
permutation s2_rr s2_read_count s1_add_node s1_add_edge s2_read_count s2_read_edges s2_commit s2_read_count s2_read_edges
