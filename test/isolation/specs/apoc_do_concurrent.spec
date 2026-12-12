# Isolation test for concurrent apoc.do.when and apoc.do.case execution
# Running do.when and do.case at the same time crashed Memgraph (its issue #3676).
# Verifies that PlexariDB's SPI-based implementation has no shared state
# corruption, and that a write run through apoc_do_when keeps the
# transaction rules of a plain write:
#
#   - while s2's write is uncommitted, s1's read through apoc_do_when does
#     not see it, and does after the commit;
#   - s1's write of the same node through apoc_do_when waits for s2's,
#     then applies on top of it: both keys are on the node.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;
    DELETE FROM pdb_edges WHERE from_node BETWEEN 8800 AND 8899;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 8800 AND 8899;

    -- Create test nodes
    INSERT INTO pdb_nodes (node_id, node_type, properties)
    SELECT i, 'apoc_test', jsonb_build_object('val', i - 8800)
    FROM generate_series(8800, 8809) i;

    -- Create test edges
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 88000 + i, 8800 + i - 1, 8800 + (i % 10), 'apoc_link'
    FROM generate_series(1, 10) i;
}

teardown
{
    DELETE FROM pdb_edges WHERE from_node BETWEEN 8800 AND 8899;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 8800 AND 8899;
}

# Session 1: do.when with true condition (executes if_query)
session s1
step s1_when_true {
    SELECT count(*) AS cnt FROM apoc_do_when(
        true,
        'SELECT node_id, node_type FROM pdb_nodes WHERE node_type = ''apoc_test'' ORDER BY node_id LIMIT 5',
        'SELECT 1 AS dummy WHERE false'
    );
}

step s1_touched {
    SELECT count(*) AS touched FROM apoc_do_when(
        true,
        'SELECT node_id FROM pdb_nodes WHERE node_id = 8800 AND properties ? ''s2_touched''',
        'SELECT 1 AS dummy WHERE false'
    );
}
step s1_when_write {
    SELECT count(*) AS cnt FROM apoc_do_when(
        true,
        'UPDATE pdb_nodes SET properties = properties || jsonb_build_object(''s1_touched'', true) WHERE node_id = 8800 RETURNING node_id',
        'SELECT 1 AS dummy WHERE false'
    );
}
step s1_show {
    SELECT properties ? 's1_touched' AS s1_key, properties ? 's2_touched' AS s2_key
    FROM pdb_nodes WHERE node_id = 8800;
}
step s1_when_false {
    SELECT count(*) AS cnt FROM apoc_do_when(
        false,
        'SELECT 1 AS dummy WHERE false',
        'SELECT node_id, node_type FROM pdb_nodes WHERE node_type = ''apoc_test'' ORDER BY node_id LIMIT 3'
    );
}

# Session 2: do.when with different queries
session s2
step s2_begin { BEGIN; }
step s2_commit { COMMIT; }
step s2_when_true {
    SELECT count(*) AS cnt FROM apoc_do_when(
        true,
        'SELECT edge_id, from_node, to_node FROM pdb_edges WHERE edge_type = ''apoc_link'' ORDER BY edge_id LIMIT 5',
        'SELECT 1 AS dummy WHERE false'
    );
}

step s2_when_write {
    SELECT count(*) AS cnt FROM apoc_do_when(
        true,
        'UPDATE pdb_nodes SET properties = properties || jsonb_build_object(''s2_touched'', true) WHERE node_id = 8800 RETURNING node_id, properties',
        'SELECT 1 AS dummy WHERE false'
    );
}

# Session 3: do.case with multiple branches
session s3
step s3_case {
    SELECT count(*) AS cnt FROM apoc_do_case(
        '[["SELECT 1 WHERE false", "SELECT ''unreachable''"],
          ["SELECT 1 WHERE true", "SELECT node_id, node_type FROM pdb_nodes WHERE node_type = ''apoc_test'' ORDER BY node_id LIMIT 4"]]'::jsonb,
        'SELECT ''else_branch'''
    );
}

step s3_case_else {
    SELECT count(*) AS cnt FROM apoc_do_case(
        '[["SELECT 1 WHERE false", "SELECT ''unreachable''"]]'::jsonb,
        'SELECT node_id FROM pdb_nodes WHERE node_type = ''apoc_test'' ORDER BY node_id LIMIT 2'
    );
}

# Test 1: Two concurrent do.when calls (the core Memgraph crash scenario)
permutation s1_when_true s2_when_true

# Test 2: do.when and do.case concurrent
permutation s1_when_true s3_case

# Test 3: All three sessions running do operations simultaneously
permutation s1_when_true s2_when_true s3_case

# Test 4: Mixed true/false conditions concurrent
permutation s1_when_false s2_when_true s3_case_else

# Test 5: a write through apoc_do_when, uncommitted, beside reads: s1
# does not see it until s2 commits.
permutation s2_begin s2_when_write s1_touched s3_case s2_commit s1_touched

# Test 5b: two writes of one node through apoc_do_when: s1's waits for
# s2's commit, then both keys are kept.
permutation s2_begin s2_when_write s1_when_write s2_commit s1_show

# Test 6: Multiple do operations from same session interleaved with others
permutation s1_when_true s1_when_false s2_when_true s3_case s3_case_else
