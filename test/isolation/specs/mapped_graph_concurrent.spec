# Isolation test: concurrent refreshes of one mapped graph, and a source
# row written while a refresh runs.
#
#   - A refresh run while another session's refresh is uncommitted ends
#     with the same graph (9 nodes, 6 edges): neither doubles the other.
#   - A refresh does not take in a source row another session has not
#     committed; the next refresh after the commit does.

setup
{
    CREATE EXTENSION IF NOT EXISTS plexaridb;

    -- Create source tables for mapped graph mapping
    CREATE TABLE IF NOT EXISTS iso_vg_departments (
        id   SERIAL PRIMARY KEY,
        name TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS iso_vg_employees (
        id      SERIAL PRIMARY KEY,
        name    TEXT NOT NULL,
        dept_id INTEGER REFERENCES iso_vg_departments(id)
    );

    TRUNCATE iso_vg_employees, iso_vg_departments CASCADE;

    INSERT INTO iso_vg_departments (id, name)
    VALUES (1, 'Engineering'), (2, 'Sales'), (3, 'Marketing');

    INSERT INTO iso_vg_employees (id, name, dept_id) VALUES
        (1, 'Alice', 1), (2, 'Bob', 1), (3, 'Carol', 2),
        (4, 'Dave', 2), (5, 'Eve', 3), (6, 'Frank', 3);

    -- Create the mapped graph
    SELECT pdb_mapped_graph_create('iso_vg_test', 'iso_vg_departments', 'id');
    SELECT pdb_mapped_graph_create('iso_vg_test', 'iso_vg_employees', 'id');
    SELECT pdb_mapped_graph_add_relation('iso_vg_test', 'iso_vg_employees', 'dept_id',
                                           'iso_vg_departments', 'WORKS_IN');
}

teardown
{
    SELECT pdb_mapped_graph_drop('iso_vg_test');
    DROP TABLE IF EXISTS iso_vg_employees;
    DROP TABLE IF EXISTS iso_vg_departments;
}

# Session 1: Refresh the mapped graph and verify node count
session s1
step s1_begin { BEGIN; }
step s1_commit { COMMIT; }
step s1_refresh {
    SELECT pdb_mapped_graph_refresh('iso_vg_test');
}

step s1_verify {
    SELECT count(*) AS total_nodes
    FROM pdb_nodes n
    JOIN pdb_graphs g ON g.graph_id = n.graph_id
    WHERE g.graph_name = 'iso_vg_test';
}

step s1_mutate_source {
    INSERT INTO iso_vg_employees (id, name, dept_id) VALUES (7, 'Grace', 1);
}

# Session 2: Also refresh the same mapped graph concurrently
session s2
step s2_refresh {
    SELECT pdb_mapped_graph_refresh('iso_vg_test');
}

step s2_verify {
    SELECT count(*) AS total_edges
    FROM pdb_edges e
    JOIN pdb_graphs g ON g.graph_id = e.graph_id
    WHERE g.graph_name = 'iso_vg_test';
}

step s2_list {
    SELECT graph_name, node_count, edge_count
    FROM pdb_mapped_graph_list()
    WHERE graph_name = 'iso_vg_test';
}

# Two refreshes, the second run while the first is uncommitted.
permutation s1_begin s1_refresh s2_refresh s1_commit s1_verify s2_verify

# A source row inserted and committed, then two refreshes.
permutation s1_mutate_source s1_refresh s2_refresh s2_verify

# Refresh, then verify, from each session.
permutation s2_refresh s1_refresh s2_list s1_verify

# A refresh while the new source row is uncommitted leaves it out; one
# after the commit takes it in.
permutation s1_begin s1_mutate_source s2_refresh s1_commit s1_verify s2_refresh s1_verify
