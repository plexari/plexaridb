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
use Time::HiRes qw(time);

my $node = PostgreSQL::Test::Cluster->new('primary');
$node->init;
# The edge topology is store-backed: its writes need the shared delta pool
# and its recovery the WAL resource manager, both of which exist only
# when plexaridb is preloaded, as every deployment must.
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor (the background worker that builds the store after writes)
# has a TAP test of its own: a build of its own beside this test's explicit
# builds would skip them with a NOTICE (check-tap-janitor.sh holds every
# store-building TAP test to this).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
# The extension installs into schema "plexaridb"; put it on the search_path so
# bare pdb_* calls resolve in every (new-session) safe_psql.
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# === Test: Algorithms on empty graph ===

my $empty_bfs = $node->safe_psql('postgres', q{
    SELECT pdb_bfs_traversal(999, 3)
});
# Should return empty array or null, not crash
ok(1, 'BFS on empty graph does not crash');

my $empty_dfs = $node->safe_psql('postgres', q{
    SELECT pdb_dfs_traversal(999, 3)
});
ok(1, 'DFS on empty graph does not crash');

# PageRank reads the store's base; build it now so the base holds the
# empty graph.
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $empty_pagerank = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 10)
});
is($empty_pagerank, '0', 'PageRank on empty graph returns 0 rows');

my $empty_triangles = $node->safe_psql('postgres', q{
    SELECT pdb_triangle_count(true)
});
is($empty_triangles, '0', 'triangle count on empty graph is 0');

# === Test: Single disconnected node ===

$node->safe_psql('postgres', q{
    SELECT pdb_create_node(1, 'lonely', '{"status": "alone"}'::jsonb)
});

my $single_bfs = $node->safe_psql('postgres', 'SELECT pdb_bfs_traversal(1, 5)');
ok(defined $single_bfs, 'BFS on single node returns result');

my $single_dfs = $node->safe_psql('postgres', 'SELECT pdb_dfs_traversal(1, 5)');
ok(defined $single_dfs, 'DFS on single node returns result');

$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $single_pagerank = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 10)
});
cmp_ok($single_pagerank, '>=', 1, 'PageRank on single node returns at least 1 row');

# === Test: Graph with no edges (multiple disconnected nodes) ===

$node->safe_psql('postgres', q{
    SELECT pdb_create_node(i, 'island')
    FROM generate_series(2, 5) AS i
});

$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $no_edge_pr = $node->safe_psql('postgres', q{
    SELECT COUNT(DISTINCT round(pagerank_score::numeric, 6)) FROM pdb_pagerank(0.85, 10, 10)
});
# With no edges, all nodes should have equal (or near-equal) rank
cmp_ok($no_edge_pr, '<=', 2,
   'PageRank on edgeless graph: nodes have similar ranks');

my $no_edge_triangles = $node->safe_psql('postgres', 'SELECT pdb_triangle_count(true)');
is($no_edge_triangles, '0', 'triangle count with no edges is 0');

# === Test: Shortest path where no path exists ===

my $no_path = $node->safe_psql('postgres', 'SELECT pdb_find_shortest_path(1, 5)');
# Should return empty/null, not crash
ok(1, 'shortest path with no connecting path does not crash');

# === Test: Self-loop graph ===

$node->safe_psql('postgres', q{
    DELETE FROM pdb_edges;
    DELETE FROM pdb_nodes;
    SELECT pdb_create_node(1, 'looper');
    SELECT pdb_create_edge(1, 1, 'self_loop');
});

my $self_bfs = $node->safe_psql('postgres', 'SELECT pdb_bfs_traversal(1, 3)');
ok(defined $self_bfs, 'BFS on self-loop graph does not crash');

my $self_pr = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 10)
});
cmp_ok($self_pr, '>=', 1, 'PageRank on self-loop graph returns results');

my $self_triangles = $node->safe_psql('postgres', 'SELECT pdb_triangle_count(true)');
ok(defined $self_triangles, 'triangle count on self-loop graph does not crash');

# === Test: algorithms from separate sessions, one after another ===

# Build a real graph for concurrent tests
$node->safe_psql('postgres', 'DELETE FROM pdb_edges');
$node->safe_psql('postgres', 'DELETE FROM pdb_nodes');
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(i, 'concurrent_algo')
    FROM generate_series(1, 50) AS i
});
$node->safe_psql('postgres', q{
    SELECT pdb_create_edge(i, (i % 50) + 1, 'link')
    FROM generate_series(1, 50) AS i
});

# Each safe_psql call is a new connection, so each algorithm runs in its own backend.
my $conc1 = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 20)
});
my $conc2 = $node->safe_psql('postgres', q{
    SELECT pdb_bfs_traversal(1, 5)
});
ok(defined $conc1 && defined $conc2, 'PageRank + BFS from separate connections succeed');

# === Test: Invalid node IDs produce error, not crash ===

# BFS with very large invalid node ID
my ($bfs_ret, $bfs_stdout, $bfs_stderr) = $node->psql('postgres',
    'SELECT pdb_bfs_traversal(999999, 3)');
# Either success (an empty result) or an error passes; a crash does not.
ok($bfs_ret == 0 || $bfs_ret == 3, 'BFS with invalid node_id: no crash (returned or errored)');

# DFS with negative node ID
my ($dfs_ret, $dfs_stdout, $dfs_stderr) = $node->psql('postgres',
    'SELECT pdb_dfs_traversal(-1, 3)');
ok($dfs_ret == 0 || $dfs_ret == 3, 'DFS with negative node_id: no crash (returned or errored)');

# Shortest path with nonexistent nodes
my ($sp_ret, $sp_stdout, $sp_stderr) = $node->psql('postgres',
    'SELECT pdb_find_shortest_path(999999, 888888)');
ok($sp_ret == 0 || $sp_ret == 3, 'shortest path with nonexistent nodes: no crash');

# === Test: Algorithm on larger graph ===

$node->safe_psql('postgres', 'DELETE FROM pdb_edges');
$node->safe_psql('postgres', 'DELETE FROM pdb_nodes');
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(i, 'medium')
    FROM generate_series(1, 200) AS i
});
$node->safe_psql('postgres', q{
    SELECT pdb_create_edge(i, ((i * 3) % 200) + 1, 'link')
    FROM generate_series(1, 200) AS i
});

my $med_pr = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 20)
});
cmp_ok($med_pr, '>=', 1, 'PageRank on 200-node graph works');

my $med_bfs = $node->safe_psql('postgres', 'SELECT pdb_bfs_traversal(1, 5)');
ok(defined $med_bfs && length($med_bfs) > 0, 'BFS on 200-node graph works');

my $med_triangles = $node->safe_psql('postgres', 'SELECT pdb_triangle_count(true)');
ok(defined $med_triangles, 'triangle count on 200-node graph works');

$node->stop;
done_testing();
