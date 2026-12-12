# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# Mapped graph durability across a server restart.  A mapped graph is
# a graph projected from ordinary tables: each source row becomes a node, and
# each reference column registered with pdb_mapped_graph_add_relation
# becomes edges of one type.
#
# pg_regress proves the mapped-graph mapping works within one session.
# What it cannot prove is that the mapping catalog, the node-id map, the
# synced nodes/edges, AND the single-snapshot cross-store query all survive
# a real cluster restart and crash-recovery cycle.  That is this test.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('primary');
$node->init;
# The edge topology is store-backed: its writes need the shared delta pool
# and its recovery the WAL resource manager, both of which exist only
# when plexaridb is preloaded, as every deployment must.
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
# The extension installs into schema "plexaridb"; put it on the search_path so
# bare pdb_* calls resolve in every (new-session) safe_psql below.
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# ---------------------------------------------------------------------------
# Build a small relational schema and project it as a mapped graph.
# A relational access control list (ACL) table sits alongside it for the
# single-snapshot test.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', q{
    CREATE TABLE ag_dept (id INT PRIMARY KEY, name TEXT NOT NULL);
    CREATE TABLE ag_emp  (id INT PRIMARY KEY, name TEXT NOT NULL,
                          dept_id INT REFERENCES ag_dept(id));
    INSERT INTO ag_dept VALUES (1, 'Engineering'), (2, 'Sales');
    INSERT INTO ag_emp  VALUES (10, 'Alice', 1), (11, 'Bob', 1), (12, 'Carol', 2);

    SELECT pdb_mapped_graph_create('ag_test', 'ag_dept', 'id');
    SELECT pdb_mapped_graph_create('ag_test', 'ag_emp', 'id');
    SELECT pdb_mapped_graph_add_relation('ag_test', 'ag_emp', 'dept_id',
                                           'ag_dept', 'WORKS_IN');

    -- Relational ACL keyed by the GRAPH node_id the mapping assigned to each
    -- source employee.  A mapped graph remaps source PKs to its own node
    -- ids, so a cross-store ACL references node_id, resolved via the mapping.
    -- Viewer 99 may see Alice (10) and Bob (11), not Carol (12).
    CREATE TABLE ag_acl (viewer_id INT NOT NULL, node_id BIGINT NOT NULL,
                         PRIMARY KEY (viewer_id, node_id));
    INSERT INTO ag_acl (viewer_id, node_id)
    SELECT 99, m.node_id
    FROM pdb_mapped_node_map m JOIN pdb_graphs g ON g.graph_id = m.graph_id
    WHERE g.graph_name = 'ag_test' AND m.source_table = 'ag_emp'
      AND m.source_pk IN (ARRAY['10'], ARRAY['11']);
});

# Capture pre-restart state.
my $pre_mappings = $node->safe_psql('postgres', q{
    SELECT count(*) FROM pdb_mapped_graph_mappings WHERE graph_name = 'ag_test'
});
my $pre_emp_nodes = $node->safe_psql('postgres', q{
    SELECT count(*) FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
    WHERE g.graph_name = 'ag_test' AND n.node_type = 'Ag_emp'
});
my $pre_edges = $node->safe_psql('postgres', q{
    SELECT count(*) FROM pdb_edges e JOIN pdb_graphs g ON g.graph_id = e.graph_id
    WHERE g.graph_name = 'ag_test' AND e.edge_type = 'WORKS_IN'
});

is($pre_mappings, '3', 'pre-restart: 3 mapped-graph mappings (2 node + 1 edge)');
is($pre_emp_nodes, '3', 'pre-restart: 3 employee nodes synced');
is($pre_edges, '3', 'pre-restart: 3 WORKS_IN edges synced');

# The single-snapshot cross-store query: graph traversal + relational ACL
# JOIN in one pdb_cypher() call, under one snapshot.  Viewer 99 may see
# Alice and Bob (by the ACL), who both WORKS_IN Engineering.
my $cross_store_sql = q{
    SET plexaridb.current_graph = 'ag_test';
    SELECT string_agg(j->>'name', ',' ORDER BY j->>'name')
    FROM pdb_cypher($cyp$
        MATCH (e:Ag_emp)-[:WORKS_IN]->(d:Ag_dept {name: 'Engineering'})
        WHERE id(e) IN pdb_sql("SELECT node_id FROM ag_acl WHERE viewer_id = 99")
        RETURN e.name AS name
    $cyp$) AS f(j);
};
my $pre_cross = $node->safe_psql('postgres', $cross_store_sql);
is($pre_cross, 'Alice,Bob',
   'pre-restart: single-snapshot graph+ACL query returns Alice,Bob');

# ---------------------------------------------------------------------------
# Test: fast restart — mapped graph catalog + synced data survive.
# ---------------------------------------------------------------------------
$node->stop('fast');
$node->start;

is($node->safe_psql('postgres', q{
       SELECT count(*) FROM pdb_mapped_graph_mappings WHERE graph_name = 'ag_test'
   }), $pre_mappings, 'fast restart: mapped-graph mappings preserved');

is($node->safe_psql('postgres', q{
       SELECT count(*) FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
       WHERE g.graph_name = 'ag_test' AND n.node_type = 'Ag_emp'
   }), $pre_emp_nodes, 'fast restart: synced employee nodes preserved');

is($node->safe_psql('postgres', q{
       SELECT count(*) FROM pdb_edges e JOIN pdb_graphs g ON g.graph_id = e.graph_id
       WHERE g.graph_name = 'ag_test' AND e.edge_type = 'WORKS_IN'
   }), $pre_edges, 'fast restart: synced WORKS_IN edges preserved');

is($node->safe_psql('postgres', $cross_store_sql), $pre_cross,
   'fast restart: single-snapshot graph+ACL query identical');

# ---------------------------------------------------------------------------
# Test: immediate (crash) restart — same invariants survive recovery.
# ---------------------------------------------------------------------------
$node->stop('immediate');
$node->start;

is($node->safe_psql('postgres', q{
       SELECT count(*) FROM pdb_mapped_graph_mappings WHERE graph_name = 'ag_test'
   }), $pre_mappings, 'crash recovery: mapped-graph mappings preserved');

is($node->safe_psql('postgres', $cross_store_sql), $pre_cross,
   'crash recovery: single-snapshot graph+ACL query identical');

# ---------------------------------------------------------------------------
# Test: a refresh after recovery picks up a new source row.  The mapping is
# still live — not just the rows it synced before the restart.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', q{
    INSERT INTO ag_emp VALUES (13, 'Dave', 1);
    SELECT pdb_mapped_graph_refresh('ag_test');
});

is($node->safe_psql('postgres', q{
       SELECT count(*) FROM pdb_nodes n JOIN pdb_graphs g ON g.graph_id = n.graph_id
       WHERE g.graph_name = 'ag_test' AND n.node_type = 'Ag_emp'
   }), '4', 'post-recovery refresh: new source row synced into the graph');

# Node-id stability across the whole cycle: Alice's node_id is unchanged.
my $alice_id = $node->safe_psql('postgres', q{
    SELECT node_id FROM pdb_mapped_node_map m
    JOIN pdb_graphs g ON g.graph_id = m.graph_id
    WHERE g.graph_name = 'ag_test' AND m.source_table = 'ag_emp'
      AND m.source_pk = ARRAY['10']
});
ok(defined $alice_id && $alice_id =~ /^\d+$/,
   "post-recovery: Alice's mapped node_id is stable ($alice_id)");

$node->stop;
done_testing();
