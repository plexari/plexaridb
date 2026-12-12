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

# Build a test graph
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(1, 'person', '{"name": "Alice"}'::jsonb);
    SELECT pdb_create_node(2, 'person', '{"name": "Bob"}'::jsonb);
    SELECT pdb_create_node(3, 'person', '{"name": "Charlie"}'::jsonb);
    SELECT pdb_create_node(4, 'person', '{"name": "Diana"}'::jsonb);
    SELECT pdb_create_edge(1, 2, 'knows');
    SELECT pdb_create_edge(2, 3, 'knows');
    SELECT pdb_create_edge(3, 4, 'knows');
    SELECT pdb_create_edge(4, 1, 'knows');
});

# Build the store's base, so PageRank reads the whole graph from it before
# the restarts below.
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

# Capture pre-restart algorithm results
my $pre_restart_pagerank = $node->safe_psql('postgres', q{
    SELECT string_agg(node_id::text || ':' || round(pagerank_score::numeric, 4)::text, ',' ORDER BY node_id)
    FROM pdb_pagerank(0.85, 20, 10)
});

# Compare BFS by reachable-node set (sorted), not traversal order — neighbour
# visitation order is not part of the durability contract.
my $pre_restart_bfs = $node->safe_psql('postgres', q{
    SELECT array_agg(n ORDER BY n) FROM unnest(pdb_bfs_traversal(1, 3)) AS n
});

# === Test: Fast shutdown preserves data ===

$node->stop('fast');
$node->start;

my $fast_nodes = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
my $fast_edges = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_edges');
is($fast_nodes, '4', 'fast shutdown: 4 nodes preserved');
is($fast_edges, '4', 'fast shutdown: 4 edges preserved');

# Extension functions work immediately
my $ver = $node->safe_psql('postgres', 'SELECT pdb_version()');
ok(defined $ver && length($ver) > 0, 'pdb_version() works after fast restart');

# === Test: Immediate shutdown preserves data ===

$node->stop('immediate');
$node->start;

my $imm_nodes = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
my $imm_edges = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_edges');
is($imm_nodes, '4', 'immediate shutdown: 4 nodes preserved');
is($imm_edges, '4', 'immediate shutdown: 4 edges preserved');

# === Test: Algorithms produce same results after restart ===

# The base is a file under $PGDATA/pdb_csr and survives the restarts.  A
# build after them must leave PageRank's scores exactly as they were before:
# the persisted graph plus a build gives the same answer.
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

my $post_restart_pagerank = $node->safe_psql('postgres', q{
    SELECT string_agg(node_id::text || ':' || round(pagerank_score::numeric, 4)::text, ',' ORDER BY node_id)
    FROM pdb_pagerank(0.85, 20, 10)
});
is($post_restart_pagerank, $pre_restart_pagerank,
   'PageRank produces same results after CSR rebuild post-restart');

my $post_restart_bfs = $node->safe_psql('postgres', q{
    SELECT array_agg(n ORDER BY n) FROM unnest(pdb_bfs_traversal(1, 3)) AS n
});
is($post_restart_bfs, $pre_restart_bfs,
   'BFS reaches the same node set after restart');

# === Test: Other algorithms work after restart ===

my $dfs = $node->safe_psql('postgres', 'SELECT pdb_dfs_traversal(1, 3)');
ok(defined $dfs && length($dfs) > 0, 'DFS works after restart');

my $shortest = $node->safe_psql('postgres', 'SELECT pdb_find_shortest_path(1, 3)');
ok(defined $shortest, 'shortest path works after restart');

my $degree = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_degree_centrality('both', 4)
});
cmp_ok($degree, '>=', 1, 'degree centrality works after restart');

my $triangles = $node->safe_psql('postgres', 'SELECT pdb_triangle_count(true)');
ok(defined $triangles, "triangle count works after restart: $triangles");

# === Test: Data modifications work after restart ===

$node->safe_psql('postgres', q{
    SELECT pdb_create_node(5, 'person', '{"name": "Eve"}'::jsonb);
    SELECT pdb_create_edge(4, 5, 'knows');
});

my $new_count = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
is($new_count, '5', 'can add new nodes after restart');

# === Test: Configuration reload doesn't break extension ===

$node->safe_psql('postgres', 'SELECT pg_reload_conf()');
my $reload_ver = $node->safe_psql('postgres', 'SELECT pdb_version()');
ok(defined $reload_ver && length($reload_ver) > 0,
   'extension works after pg_reload_conf()');

my $reload_count = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
is($reload_count, '5', 'data intact after config reload');

# === Test: the node epoch across a restart ===
# Primary readers ask a shared-memory mirror of the node epoch, which a
# restart loses: it reloads from pdb_store_node_epoch, which evaluates the
# committed writers' rows against the last build's snapshot.  A node
# written after the build stays a writer the base lacks across the
# restart, so the label count comes from the table (6); a build certifies
# it again, and that survives a restart too.
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($node->safe_psql('postgres', 'SELECT live = built FROM pdb_store_node_epoch'),
   't', 'epoch: current after a build');
$node->safe_psql('postgres',
    q{SELECT pdb_create_node(6, 'person', '{"name": "Fay"}'::jsonb)});
is($node->safe_psql('postgres', 'SELECT live = built FROM pdb_store_node_epoch'),
   'f', 'epoch: stale after a committed node write');
$node->stop('immediate');
$node->start;
my $after_crash = $node->safe_psql('postgres', q{
    SET plexaridb.count_store_paths = on;
    SELECT (SELECT live = built FROM pdb_store_node_epoch)::text || '|' ||
           (SELECT r->>'c' FROM pdb_cypher('MATCH (n:person) RETURN count(n) AS c') r)
});
is($after_crash, 'false|6',
   'epoch: still stale after an immediate restart; the count reads the table');
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$node->stop('fast');
$node->start;
my $after_build = $node->safe_psql('postgres', q{
    SET plexaridb.count_store_paths = on;
    SELECT (SELECT live = built FROM pdb_store_node_epoch)::text || '|' ||
           (SELECT r->>'c' FROM pdb_cypher('MATCH (n:person) RETURN count(n) AS c') r) || '|' ||
           pdb_count_store_hits()
});
is($after_build, 'true|6|1',
   'epoch: current after a build and a restart; the store tally answers');

$node->stop;
done_testing();
