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
use File::Temp qw(tempdir);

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

$node->safe_psql('postgres', 'CREATE DATABASE backupdb');
$node->safe_psql('backupdb', 'CREATE EXTENSION plexaridb');
# The extension installs into schema "plexaridb"; put it on the search_path so
# bare pdb_* calls resolve.  (pg_dump does not carry database-level settings,
# so restoredb gets its own ALTER below.)
$node->safe_psql('backupdb',
    'ALTER DATABASE backupdb SET search_path = plexaridb, public');

# Build a graph to back up
$node->safe_psql('backupdb', q{
    SELECT pdb_create_node(1, 'person', '{"name": "Alice"}'::jsonb);
    SELECT pdb_create_node(2, 'person', '{"name": "Bob"}'::jsonb);
    SELECT pdb_create_node(3, 'person', '{"name": "Charlie"}'::jsonb);
    SELECT pdb_create_node(4, 'person', '{"name": "Diana"}'::jsonb);
    SELECT pdb_create_node(5, 'person', '{"name": "Eve"}'::jsonb);
    SELECT pdb_create_edge(1, 2, 'knows');
    SELECT pdb_create_edge(2, 3, 'knows');
    SELECT pdb_create_edge(3, 4, 'knows');
    SELECT pdb_create_edge(4, 5, 'knows');
    SELECT pdb_create_edge(5, 1, 'knows');
    SELECT pdb_create_edge(1, 3, 'knows');
});

# Capture pre-backup state
my $pre_nodes = $node->safe_psql('backupdb', 'SELECT COUNT(*) FROM pdb_nodes');
my $pre_edges = $node->safe_psql('backupdb', 'SELECT COUNT(*) FROM pdb_edges');
is($pre_nodes, '5', 'pre-backup: 5 nodes');
is($pre_edges, '6', 'pre-backup: 6 edges');

# Build the store's base so the algorithm captures below read a fresh base.
# The restore side builds the same way, so the before and after comparisons
# read two bases built from the same rows.
$node->safe_psql('backupdb', 'SELECT pdb_graph_store_build()');

# Capture algorithm results before backup
my $pre_pagerank = $node->safe_psql('backupdb', q{
    SELECT string_agg(node_id::text || ':' || round(pagerank_score::numeric, 4)::text, ',' ORDER BY node_id)
    FROM pdb_pagerank(0.85, 20, 10)
});

# Compare BFS by reachable-node SET, not traversal order: neighbour visitation
# order depends on physical edge order, which COPY restore does not preserve.
# Both sides must reach the same nodes.
my $pre_bfs = $node->safe_psql('backupdb', q{
    SELECT array_agg(n ORDER BY n) FROM unnest(pdb_bfs_traversal(1, 3)) AS n
});

my $pre_triangles = $node->safe_psql('backupdb', 'SELECT pdb_triangle_count(true)');

# === Test: pg_dump succeeds (extension structure) ===

my $dump_dir = tempdir(CLEANUP => 1);
my $dump_file = "$dump_dir/backupdb.sql";

$node->command_ok(
    ['pg_dump', '-d', $node->connstr('backupdb'), '-f', $dump_file],
    'pg_dump of database with extension succeeds'
);

ok(-s $dump_file, 'dump file is non-empty');

# === Test: Schema-only dump works ===

my $schema_file = "$dump_dir/backupdb_schema.sql";
$node->command_ok(
    ['pg_dump', '-d', $node->connstr('backupdb'), '-f', $schema_file, '--schema-only'],
    'pg_dump --schema-only succeeds'
);
ok(-s $schema_file, 'schema-only dump file is non-empty');

# === Test: Backup and restore with COPY (recommended for extension tables) ===
# Extension-owned tables require COPY TO/FROM for data backup since pg_dump
# skips data for extension member objects (by design). This tests the
# production-recommended backup strategy.

# The edge row is split into a topology row and a payload row: pdb_edges is
# a view, so the copy takes the two tables behind it plus the type catalog
# their edge_type_id points at (ids are per database; a restore without the
# catalog has typeless edges).
my $nodes_copy    = "$dump_dir/pdb_nodes.copy";
my $types_copy    = "$dump_dir/pdb_edge_types.copy";
my $topology_copy = "$dump_dir/pdb_edges_topology.copy";
my $payload_copy  = "$dump_dir/pdb_edge_payload.copy";

$node->safe_psql('backupdb', "COPY pdb_nodes TO '$nodes_copy'");
$node->safe_psql('backupdb', "COPY pdb_edge_types TO '$types_copy'");
$node->safe_psql('backupdb', "COPY pdb_edges_topology TO '$topology_copy'");
$node->safe_psql('backupdb', "COPY pdb_edge_payload TO '$payload_copy'");

ok(-s $nodes_copy,    'COPY TO for pdb_nodes produced non-empty file');
ok(-s $types_copy,    'COPY TO for pdb_edge_types produced non-empty file');
ok(-s $topology_copy, 'COPY TO for pdb_edges_topology produced non-empty file');

# Create restore target and install extension
$node->safe_psql('postgres', 'CREATE DATABASE restoredb');
$node->safe_psql('restoredb', 'CREATE EXTENSION plexaridb');
$node->safe_psql('restoredb',
    'ALTER DATABASE restoredb SET search_path = plexaridb, public');

# Restore data via COPY FROM: the nodes, then the type catalog (emptied
# first, so the copied ids are the only ones), then topology, then payload.
# The count triggers on the topology table add to the copied counts, so the
# count store is rebuilt afterwards.
$node->safe_psql('restoredb', "COPY pdb_nodes FROM '$nodes_copy'");
$node->safe_psql('restoredb', "TRUNCATE pdb_edge_types");
$node->safe_psql('restoredb', "COPY pdb_edge_types FROM '$types_copy'");
$node->safe_psql('restoredb', "COPY pdb_edges_topology FROM '$topology_copy'");
$node->safe_psql('restoredb', "COPY pdb_edge_payload FROM '$payload_copy'");
$node->safe_psql('restoredb', 'SELECT pdb_count_store_rebuild()');

# Update sequences after COPY restore
$node->safe_psql('restoredb', q{
    SELECT setval('pdb_edge_id_seq', (SELECT COALESCE(MAX(edge_id), 1) FROM pdb_edges_topology))
});

# Build the restored database's base, as the original's was built before
# its captures, so traversal and algorithm results compare like for like.
$node->safe_psql('restoredb', 'SELECT pdb_graph_store_build()');

# Verify row counts match
my $post_nodes = $node->safe_psql('restoredb', 'SELECT COUNT(*) FROM pdb_nodes');
my $post_edges = $node->safe_psql('restoredb', 'SELECT COUNT(*) FROM pdb_edges');
is($post_nodes, $pre_nodes, 'restored: node count matches');
is($post_edges, $pre_edges, 'restored: edge count matches');

# Verify data content
my $alice = $node->safe_psql('restoredb', q{
    SELECT properties->>'name' FROM pdb_nodes WHERE node_id = 1
});
is($alice, 'Alice', 'restored: node properties intact');

# === Test: Restored graph produces same algorithm results ===

my $post_pagerank = $node->safe_psql('restoredb', q{
    SELECT string_agg(node_id::text || ':' || round(pagerank_score::numeric, 4)::text, ',' ORDER BY node_id)
    FROM pdb_pagerank(0.85, 20, 10)
});
is($post_pagerank, $pre_pagerank, 'restored: PageRank results match original');

my $post_bfs = $node->safe_psql('restoredb', q{
    SELECT array_agg(n ORDER BY n) FROM unnest(pdb_bfs_traversal(1, 3)) AS n
});
is($post_bfs, $pre_bfs, 'restored: BFS reaches the same node set as original');

my $post_triangles = $node->safe_psql('restoredb', 'SELECT pdb_triangle_count(true)');
is($post_triangles, $pre_triangles, 'restored: triangle count matches original');

# === Test: Extension version preserved ===

my $restored_ver = $node->safe_psql('restoredb', q{
    SELECT extversion = plexaridb.pdb_version() FROM pg_extension WHERE extname = 'plexaridb'
});
is($restored_ver, 't', 'restored: extension version matches the binary');

# === Test: Restored database is fully functional ===

$node->safe_psql('restoredb', q{
    SELECT pdb_create_node(10, 'new_person', '{"name": "Frank"}'::jsonb);
    SELECT pdb_create_edge(5, 10, 'knows');
});

my $new_count = $node->safe_psql('restoredb', 'SELECT COUNT(*) FROM pdb_nodes');
is($new_count, '6', 'restored: can add new nodes');

# Cleanup
$node->safe_psql('postgres', 'DROP DATABASE backupdb');
$node->safe_psql('postgres', 'DROP DATABASE restoredb');

$node->stop;
done_testing();
