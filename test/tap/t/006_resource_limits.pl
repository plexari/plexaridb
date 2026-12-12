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

# === Test: a large graph created and deleted three times; the server stays up ===

for my $round (1..3) {
    # Build the graph with one set-based INSERT rather than a pdb_create_node
    # call per row, whose per-call overhead dominates at this size.  The
    # INSERT still exercises
    # the create and delete cycle this test is for, and keeps the test short.
    $node->safe_psql('postgres', q{
        INSERT INTO pdb_nodes (node_id, node_type, node_labels)
        SELECT i, 'stress', ARRAY['stress']
        FROM generate_series(1, 10000) AS i
    });

    my $count = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
    is($count, '10000', "round $round: 10K nodes created");

    # pdb_edges.edge_id has no default sequence, so supply it explicitly.
    $node->safe_psql('postgres', q{
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        SELECT i, ((i - 1) % 10000) + 1, ((i * 7) % 10000) + 1, 'stress_edge'
        FROM generate_series(1, 30000) AS i
    });

    my $ecount = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_edges');
    is($ecount, '30000', "round $round: 30K edges created");

    # Build the store's base, then run an algorithm over the whole graph to
    # exercise its memory use.
    $node->safe_psql('postgres', q{
        SELECT pdb_graph_store_build();
        SELECT COUNT(*) FROM pdb_pagerank(0.85, 5, 10);
    });

    # Delete everything
    $node->safe_psql('postgres', q{
        DELETE FROM pdb_edges;
        DELETE FROM pdb_nodes;
    });

    my $after_count = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
    is($after_count, '0', "round $round: all nodes deleted");
}

ok(1, '3 rounds of 10K node create/delete completed — server stable');

# === Test: Very deep BFS traversal on chain graph ===

# Build a chain: 1→2→3→...→100
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(i, 'chain')
    FROM generate_series(1, 100) AS i;
    SELECT pdb_create_edge(i, i + 1, 'next')
    FROM generate_series(1, 99) AS i;
});

my $deep_bfs = $node->safe_psql('postgres', 'SELECT pdb_bfs_traversal(1, 10)');
ok(defined $deep_bfs && length($deep_bfs) > 0, 'deep BFS (depth=10) on chain graph succeeds');

my $very_deep_bfs = $node->safe_psql('postgres', 'SELECT pdb_bfs_traversal(1, 50)');
ok(defined $very_deep_bfs && length($very_deep_bfs) > 0, 'very deep BFS (depth=50) on chain graph succeeds');

# === Test: High fan-out graph ===

$node->safe_psql('postgres', q{
    DELETE FROM pdb_edges;
    DELETE FROM pdb_nodes;
});

# One hub node connected to 1000 leaf nodes
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(1, 'hub');
    SELECT pdb_create_node(i, 'leaf')
    FROM generate_series(2, 1001) AS i;
    SELECT pdb_create_edge(1, i, 'fan_out')
    FROM generate_series(2, 1001) AS i;
});

my $fan_bfs = $node->safe_psql('postgres', 'SELECT pdb_bfs_traversal(1, 1)');
ok(defined $fan_bfs && length($fan_bfs) > 0, 'BFS on high fan-out (1000 edges) succeeds');

my $fan_neighbors = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_neighbors(1, 'out')
});
is($fan_neighbors, '1000', 'hub has 1000 outgoing neighbors');

my $fan_pr = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_pagerank(0.85, 5, 10)
});
cmp_ok($fan_pr, '>=', 1, 'PageRank on fan-out graph succeeds');

# === Test: algorithms from separate sessions, one after another ===

$node->safe_psql('postgres', 'DELETE FROM pdb_edges');
$node->safe_psql('postgres', 'DELETE FROM pdb_nodes');
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(i, 'multi_conn')
    FROM generate_series(1, 100) AS i
});
$node->safe_psql('postgres', q{
    SELECT pdb_create_edge(i, ((i * 3) % 100) + 1, 'link')
    FROM generate_series(1, 100) AS i
});

# Each safe_psql call is a new connection, so each algorithm runs in its own backend.
my $mc1 = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 10)
});
my $mc2 = $node->safe_psql('postgres', 'SELECT pdb_bfs_traversal(1, 5)');
my $mc3 = $node->safe_psql('postgres', 'SELECT pdb_triangle_count(true)');

ok(defined $mc1 && defined $mc2 && defined $mc3,
   'multiple algorithm executions from different connections succeed');

# === Test: Server stability after heavy workload ===

# Verify the server is still responsive
my $health = $node->safe_psql('postgres', 'SELECT 1');
is($health, '1', 'server responsive after heavy workload');

my $ext_ok = $node->safe_psql('postgres', q{
    SELECT extversion = plexaridb.pdb_version() FROM pg_extension WHERE extname = 'plexaridb'
});
is($ext_ok, 't', 'extension healthy after heavy workload');

$node->stop;
done_testing();
