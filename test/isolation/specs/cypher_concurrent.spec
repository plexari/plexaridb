# Isolation test for concurrent Cypher query execution: Cypher reads and
# writes from three sessions, with a writer's transaction held open across
# the others' steps.  An uncommitted CREATE is seen by its own session and
# by no other; after the commit every session counts it.  Two open writers
# creating nodes of one label do not wait on each other.
# NOTE: Cannot use Cypher property map syntax {key: val} because the spec
# parser treats } as end-of-block. Use label-only patterns and SET instead.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE edge_type = 'CYPHER_LINK';
    DELETE FROM pdb_nodes WHERE node_type = 'CypherIso';
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type = 'CYPHER_LINK';
    DELETE FROM pdb_nodes WHERE node_type = 'CypherIso';
}

# Session 1: Creates nodes and edges via Cypher
session s1
step s1_begin { BEGIN; }
step s1_commit { COMMIT; }
step s1_create_nodes {
    SELECT * FROM pdb_cypher('CREATE (n:CypherIso)');
    SELECT * FROM pdb_cypher('CREATE (n:CypherIso)');
    SELECT * FROM pdb_cypher('CREATE (n:CypherIso)');
}

step s1_read {
    SELECT * FROM pdb_cypher(
        'MATCH (n:CypherIso) RETURN count(n) AS total'
    );
}

step s1_create_edges {
    SELECT * FROM pdb_cypher(
        'MATCH (a:CypherIso), (b:CypherIso) WHERE id(a) <> id(b) CREATE (a)-[:CYPHER_LINK]->(b)'
    );
}

# Session 2: Concurrent reads via Cypher
session s2
step s2_read_count {
    SELECT * FROM pdb_cypher(
        'MATCH (n:CypherIso) RETURN count(n) AS total'
    );
}

step s2_read_edges {
    SELECT * FROM pdb_cypher(
        'MATCH (a:CypherIso)-[r:CYPHER_LINK]->(b:CypherIso) RETURN count(r) AS edge_count'
    );
}

# Session 3: Concurrent writes via Cypher
session s3
step s3_begin { BEGIN; }
step s3_commit { COMMIT; }
step s3_create_more {
    SELECT * FROM pdb_cypher('CREATE (n:CypherIso)');
    SELECT * FROM pdb_cypher('CREATE (n:CypherIso)');
}

step s3_read {
    SELECT * FROM pdb_cypher(
        'MATCH (n:CypherIso) RETURN count(n) AS total'
    );
}

# Uncommitted nodes: s1 counts its 3, s2 counts 0 until s1 commits.
permutation s1_begin s1_create_nodes s1_read s2_read_count s1_commit s2_read_count

# Edges created in s1's open transaction are not counted by s2 until the
# commit.
permutation s1_create_nodes s1_begin s1_create_edges s2_read_edges s1_commit s2_read_edges

# Two open writers of one label: neither waits; each counts the
# committed nodes and its own.
permutation s1_create_nodes s3_begin s3_create_more s1_begin s1_create_nodes s3_read s1_read s3_commit s1_read s1_commit s2_read_count
