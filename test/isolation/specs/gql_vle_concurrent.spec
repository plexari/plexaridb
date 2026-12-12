# Isolation test for concurrent GQL variable-length path queries
# Tests that two sessions running different path expansion patterns
# on the same graph do not crash or produce incorrect results, and that a
# path query reads under its transaction's snapshot: s3 adds an edge
# 4005 -> 4001 that closes a cycle, and a query does not walk it while
# s3's insert is uncommitted, nor in a REPEATABLE READ transaction begun
# before the commit.  With the edge, the four-hop walk from 4001 returns
# to 4001 (4001 -> 4006 -> 4007 -> 4005 -> 4001), and every node is
# reachable from some node.
# NOTE: Cannot use Cypher property map syntax {key: val} because the spec
# parser treats } as end-of-block. Use label-only patterns and SET instead.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    -- Clean up test data
    DELETE FROM pdb_edges WHERE edge_type IN ('GQL_PATH', 'GQL_ALT');
    DELETE FROM pdb_nodes WHERE node_type = 'IsoGql';

    -- Create a small graph with branching paths:
    --   1 -> 2 -> 3 -> 4 -> 5  (main chain)
    --   1 -> 6 -> 7 -> 5        (alternate path)
    --   2 -> 8 -> 4              (shortcut)
    -- node_labels, so Cypher's MATCH (:IsoGql) finds the rows.
    INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
    SELECT 4000 + i, 'IsoGql',
           jsonb_build_object('name', 'gql_' || i, 'rank', i), ARRAY['IsoGql']
    FROM generate_series(1, 8) i
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = 4000 + i);

    -- Main chain
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (40001, 4001, 4002, 'GQL_PATH'),
        (40002, 4002, 4003, 'GQL_PATH'),
        (40003, 4003, 4004, 'GQL_PATH'),
        (40004, 4004, 4005, 'GQL_PATH');

    -- Alternate path
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (40005, 4001, 4006, 'GQL_ALT'),
        (40006, 4006, 4007, 'GQL_ALT'),
        (40007, 4007, 4005, 'GQL_ALT');

    -- Shortcut
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (40008, 4002, 4008, 'GQL_PATH'),
        (40009, 4008, 4004, 'GQL_PATH');
}

teardown
{
    DELETE FROM pdb_edges WHERE edge_type IN ('GQL_PATH', 'GQL_ALT');
    DELETE FROM pdb_nodes WHERE node_type = 'IsoGql';
}

# Session 1: Variable-length path queries (walk-style, allows repeated nodes)
session s1
step s1_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_commit { COMMIT; }
step s1_vle_short {
    SELECT * FROM pdb_cypher(
        'MATCH (a:IsoGql)-[*1..2]->(b:IsoGql) WHERE id(a) = 4001 RETURN b.name AS name'
    );
}

step s1_vle_long {
    SELECT * FROM pdb_cypher(
        'MATCH (a:IsoGql)-[*1..4]->(b:IsoGql) WHERE id(a) = 4001 RETURN b.name AS name'
    );
}

step s1_vle_all_paths {
    SELECT * FROM pdb_cypher(
        'MATCH p = (a:IsoGql)-[*1..4]->(b:IsoGql) WHERE id(a) = 4001 AND id(b) = 4005 RETURN length(p) AS hops'
    );
}

# Session 2: Different path queries on the same graph
session s2
step s2_vle_reverse {
    SELECT * FROM pdb_cypher(
        'MATCH (a:IsoGql)<-[*1..3]-(b:IsoGql) WHERE id(a) = 4005 RETURN b.name AS name'
    );
}

step s2_vle_typed {
    SELECT * FROM pdb_cypher(
        'MATCH (a:IsoGql)-[:GQL_ALT*1..3]->(b:IsoGql) WHERE id(a) = 4001 RETURN b.name AS name'
    );
}

step s2_vle_count {
    SELECT * FROM pdb_cypher(
        'MATCH (a:IsoGql)-[*1..4]->(b:IsoGql) RETURN count(DISTINCT b) AS reachable'
    );
}

# Session 3: Writes to the graph during path traversals
session s3
step s3_begin { BEGIN; }
step s3_commit { COMMIT; }
step s3_add_edge {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (40010, 4005, 4001, 'GQL_PATH');
}

step s3_verify {
    SELECT count(*) AS total_edges
    FROM pdb_edges WHERE edge_type IN ('GQL_PATH', 'GQL_ALT');
}

# Test: Two sessions running different VLE patterns concurrently
permutation s1_vle_short s2_vle_reverse s1_vle_long s2_vle_typed

# Test: Long path search while counting reachable nodes
permutation s1_vle_all_paths s2_vle_count

# Path queries while the cycle edge is uncommitted, then committed.
permutation s3_begin s3_add_edge s1_vle_long s2_vle_count s3_commit s1_vle_long s2_vle_count s3_verify

# A REPEATABLE READ snapshot keeps the graph without the cycle across
# s3's commit.
permutation s1_rr s1_vle_long s3_add_edge s1_vle_long s1_commit s1_vle_long

# Test: Typed vs untyped path expansion concurrently
permutation s2_vle_typed s1_vle_long s2_vle_count
