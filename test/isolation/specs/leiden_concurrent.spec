# Isolation test for concurrent Leiden community detection.  Tests that
# concurrent Leiden executions don't interfere with each other, and that
# Leiden reads under its transaction's snapshot while s3 adds a node to
# the 20-node ring: a REPEATABLE READ transaction assigns 20 nodes before
# and after s3 commits, and 21 once it starts again; while s3's insert is
# uncommitted another session assigns 20.  The ring of 20 falls into three
# communities, and PageRank ranks its ten best alike.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node >= 9000 AND from_node <= 9099;
    DELETE FROM pdb_nodes WHERE node_id >= 9000 AND node_id <= 9099;

    -- Create test graph (20 nodes in 9000 range)
    INSERT INTO pdb_nodes (node_id, node_type)
    SELECT i, 'iso_leiden'
    FROM generate_series(9000, 9019) i;

    -- Create ring edges
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 90000 + i, 9000 + i - 1, 9000 + (i % 20), 'link'
    FROM generate_series(1, 20) i;
}

teardown
{
    DELETE FROM pdb_edges WHERE from_node >= 9000 AND from_node <= 9099;
    DELETE FROM pdb_nodes WHERE node_id >= 9000 AND node_id <= 9099;
}

session s1
step s1_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_commit { COMMIT; }
step s1_assigned {
    SELECT count(*) AS assigned FROM pdb_leiden_communities(
        ARRAY(SELECT node_id FROM pdb_nodes WHERE node_type = 'iso_leiden' ORDER BY node_id),
        1.0, 0.01, 10
    );
}
step s1_leiden {
    SELECT count(*) AS assigned, count(DISTINCT community_id) AS communities FROM pdb_leiden_communities(
        ARRAY(SELECT node_id::integer FROM pdb_nodes WHERE node_type = 'iso_leiden' ORDER BY node_id),
        1.0, 0.01, 10
    );
}

session s2
step s2_leiden {
    SELECT count(*) AS assigned, count(DISTINCT community_id) AS communities FROM pdb_leiden_communities(
        ARRAY(SELECT node_id::integer FROM pdb_nodes WHERE node_type = 'iso_leiden' ORDER BY node_id),
        1.0, 0.01, 10
    );
}

session s3
step s3_begin { BEGIN; }
step s3_commit { COMMIT; }
step s3_grow {
    INSERT INTO pdb_nodes (node_id, node_type) VALUES (9020, 'iso_leiden');
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (90021, 9019, 9020, 'link');
}
step s3_pagerank {
    SELECT count(*) AS ranked, count(*) FILTER (WHERE node_id BETWEEN 9000 AND 9019) AS ours,
           round(min(pagerank_score)::numeric, 4) AS low, round(max(pagerank_score)::numeric, 4) AS high
    FROM pdb_pagerank(0.85, 10, 10);
}

# Test: Two concurrent Leiden executions
permutation s1_leiden s2_leiden

# Test: Leiden and PageRank concurrently
permutation s1_leiden s3_pagerank

# Test: All three concurrent
permutation s1_leiden s2_leiden s3_pagerank

# Test: a REPEATABLE READ snapshot across s3's committed node
permutation s1_rr s1_assigned s3_grow s1_assigned s2_leiden s1_commit s1_assigned

# Test: s3's node uncommitted while Leiden runs
permutation s3_begin s3_grow s1_assigned s2_leiden s3_commit s1_assigned
