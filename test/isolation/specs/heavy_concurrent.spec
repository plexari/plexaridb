# Heavy concurrent algorithm test: PageRank, Leiden and the triangle count
# run beside one another and beside a writer.  The graph is a 25-node
# ring with an edge from each node to the one two along, 25 triangles; s4
# adds a chord 3000 -> 3003, which closes more.
#
#   - A REPEATABLE READ transaction counts the same triangles before and
#     after s4 commits the chord, and more once it starts again.
#   - While s4's chord is uncommitted, the other sessions count and rank
#     without it, and without waiting.
#   - PageRank keeps the ten best of the 25 nodes, which the ring's symmetry
#     ranks alike; Leiden places all 25 in four communities.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node >= 3000 AND from_node <= 3099;
    DELETE FROM pdb_nodes WHERE node_id >= 3000 AND node_id <= 3099;

    -- Create a 25-node graph with rich connectivity
    INSERT INTO pdb_nodes (node_id, node_type)
    SELECT i, 'iso_heavy'
    FROM generate_series(3000, 3024) i;

    -- Ring edges
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 30000 + (i - 3000), i, 3000 + ((i - 3000 + 1) % 25), 'ring'
    FROM generate_series(3000, 3024) i;

    -- Cross edges for triangles (connect i to i+2)
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 30030 + (i - 3000), i, 3000 + ((i - 3000 + 2) % 25), 'cross'
    FROM generate_series(3000, 3024) i;
}

teardown
{
    DELETE FROM pdb_edges WHERE from_node >= 3000 AND from_node <= 3099;
    DELETE FROM pdb_nodes WHERE node_id >= 3000 AND node_id <= 3099;
}

session s1
step s1_rr { BEGIN ISOLATION LEVEL REPEATABLE READ; }
step s1_triangles { SELECT pdb_triangle_count(true) AS triangles; }
step s1_commit { COMMIT; }
step s1_pagerank {
    SELECT count(*) AS ranked, count(*) FILTER (WHERE node_id BETWEEN 3000 AND 3024) AS ours,
           round(min(pagerank_score)::numeric, 4) AS low, round(max(pagerank_score)::numeric, 4) AS high
    FROM pdb_pagerank(0.85, 10, 10);
}

session s2
step s2_leiden {
    SELECT count(*) AS assigned, count(DISTINCT community_id) AS communities FROM pdb_leiden_communities(
        ARRAY(SELECT node_id::integer FROM pdb_nodes WHERE node_type = 'iso_heavy' ORDER BY node_id),
        1.0, 0.01, 10
    );
}

session s3
step s3_triangles {
    SELECT pdb_triangle_count(true) AS triangles;
}

session s4
step s4_begin { BEGIN; }
step s4_chord {
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (30090, 3000, 3003, 'chord');
}
step s4_commit { COMMIT; }

# Test: PageRank and Leiden concurrently
permutation s1_pagerank s2_leiden

# Test: All three heavy algorithms concurrently
permutation s1_pagerank s2_leiden s3_triangles

# Test: Triangle count with PageRank
permutation s3_triangles s1_pagerank

# Test: a REPEATABLE READ triangle count across a committed chord, with
# Leiden run in between.
permutation s1_rr s1_triangles s4_chord s1_triangles s2_leiden s1_commit s1_triangles

# Test: the chord uncommitted while all three algorithms run.
permutation s4_begin s4_chord s1_triangles s1_pagerank s2_leiden s3_triangles s4_commit s1_triangles
