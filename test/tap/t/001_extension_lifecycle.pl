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
$node->start;

# Test 1: CREATE EXTENSION succeeds on fresh database
my $result = $node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
ok(1, 'CREATE EXTENSION plexaridb succeeds');
# The extension installs into schema "plexaridb"; put it on the search_path so
# bare pdb_* calls resolve.  Persists across the DROP/re-CREATE cycles below.
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# Test 2: Extension version matches expected
my $version = $node->safe_psql('postgres', q{
    SELECT extversion = plexaridb.pdb_version() FROM pg_extension WHERE extname = 'plexaridb'
});
is($version, 't', 'extension version matches the binary');

# Test 3: Core tables exist
my $tables = $node->safe_psql('postgres', q{
    SELECT string_agg(tablename, ',' ORDER BY tablename)
    FROM pg_tables
    WHERE tablename IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
});
is($tables, 'pdb_edge_payload,pdb_edges_topology,pdb_nodes',
   'core tables pdb_nodes, pdb_edges_topology and pdb_edge_payload exist');
my $edge_view = $node->safe_psql('postgres', q{
    SELECT relkind FROM pg_class WHERE oid = 'plexaridb.pdb_edges'::regclass
});
is($edge_view, 'v', 'pdb_edges is the view over the edge tables');

# Test 4: pdb_nodes table has expected columns
my $node_cols = $node->safe_psql('postgres', q{
    SELECT string_agg(column_name, ',' ORDER BY ordinal_position)
    FROM information_schema.columns
    WHERE table_name = 'pdb_nodes'
});
like($node_cols, qr/node_id/, 'pdb_nodes has node_id column');
like($node_cols, qr/node_type/, 'pdb_nodes has node_type column');
like($node_cols, qr/properties/, 'pdb_nodes has properties column');

# Test 5: the pdb_edges view has the expected columns
my $edge_cols = $node->safe_psql('postgres', q{
    SELECT string_agg(column_name, ',' ORDER BY ordinal_position)
    FROM information_schema.columns
    WHERE table_name = 'pdb_edges'
});
like($edge_cols, qr/edge_id/, 'pdb_edges has edge_id column');
like($edge_cols, qr/from_node/, 'pdb_edges has from_node column');
like($edge_cols, qr/to_node/, 'pdb_edges has to_node column');

# Test 6: Extension functions are registered (check a reasonable count)
my $func_count = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pg_proc p
    JOIN pg_namespace n ON p.pronamespace = n.oid
    WHERE n.nspname = 'plexaridb' AND p.proname LIKE 'pdb_%'
});
cmp_ok($func_count, '>=', 100, "at least 100 pdb_* functions registered (got $func_count)");

# Test 7: Key functions exist
my @key_functions = qw(
    pdb_create_node pdb_create_edge pdb_neighbors
    pdb_bfs_traversal pdb_dfs_traversal pdb_find_shortest_path
    pdb_pagerank pdb_leiden_communities pdb_version
);
for my $fname (@key_functions) {
    my $exists = $node->safe_psql('postgres', qq{
        SELECT COUNT(*) FROM pg_proc WHERE proname = '$fname'
    });
    cmp_ok($exists, '>=', 1, "function $fname exists");
}

# Test 8: pdb_version returns a value
my $ver = $node->safe_psql('postgres', 'SELECT pdb_version()');
ok(defined $ver && length($ver) > 0, "pdb_version() returns a value: $ver");

# Test 9: DROP EXTENSION CASCADE cleans up
$node->safe_psql('postgres', 'DROP EXTENSION plexaridb CASCADE');
my $ext_gone = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pg_extension WHERE extname = 'plexaridb'
});
is($ext_gone, '0', 'extension is removed after DROP');

my $tables_gone = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pg_tables
    WHERE tablename IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
});
is($tables_gone, '0', 'tables cleaned up after DROP EXTENSION CASCADE');

my $funcs_gone = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pg_proc p
    JOIN pg_namespace n ON p.pronamespace = n.oid
    WHERE n.nspname = 'plexaridb' AND p.proname LIKE 'pdb_%'
});
is($funcs_gone, '0', 'functions cleaned up after DROP EXTENSION CASCADE');

# Test 10: Re-CREATE after DROP (full round-trip)
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
my $recreate_ver = $node->safe_psql('postgres', q{
    SELECT extversion = plexaridb.pdb_version() FROM pg_extension WHERE extname = 'plexaridb'
});
is($recreate_ver, 't', 're-created extension version matches the binary');

# Test 11: Basic functionality works after re-create
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(1, 'test', '{"k":"v"}'::jsonb)
});
my $count = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
is($count, '1', 'node creation works after re-create');

$node->safe_psql('postgres', 'DROP EXTENSION plexaridb CASCADE');

# Test 12: ten CREATE/DROP cycles in a row leave nothing behind
for my $i (1..10) {
    $node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
    $node->safe_psql('postgres', 'DROP EXTENSION plexaridb CASCADE');
}
ok(1, '10 rapid CREATE/DROP cycles completed without error');

# Verify clean state after cycles
my $leak_check = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pg_tables WHERE tablename LIKE 'pdb_%'
});
is($leak_check, '0', 'no orphan tables after 10 CREATE/DROP cycles');

# Test 13: the extension installs in two databases at once
$node->safe_psql('postgres', 'CREATE DATABASE testdb1');
$node->safe_psql('postgres', 'CREATE DATABASE testdb2');
$node->safe_psql('testdb1', 'CREATE EXTENSION plexaridb');
$node->safe_psql('testdb2', 'CREATE EXTENSION plexaridb');
# Each database needs the extension schema on its own search_path.
$node->safe_psql('testdb1',
    'ALTER DATABASE testdb1 SET search_path = plexaridb, public');
$node->safe_psql('testdb2',
    'ALTER DATABASE testdb2 SET search_path = plexaridb, public');

my $db1_ext = $node->safe_psql('testdb1', q{
    SELECT COUNT(*) FROM pg_extension WHERE extname = 'plexaridb'
});
my $db2_ext = $node->safe_psql('testdb2', q{
    SELECT COUNT(*) FROM pg_extension WHERE extname = 'plexaridb'
});
is($db1_ext, '1', 'extension exists in testdb1');
is($db2_ext, '1', 'extension exists in testdb2');

# Functional smoke: each database is independently usable end-to-end, and the
# two are isolated (a write in testdb1 is invisible in testdb2).
$node->safe_psql('testdb1', "SELECT pdb_create_node(99001, 'test', '{}'::jsonb)");
is($node->safe_psql('testdb1', 'SELECT COUNT(*) FROM pdb_nodes'), '1',
   'pdb_create_node works in testdb1');
is($node->safe_psql('testdb2', 'SELECT COUNT(*) FROM pdb_nodes'), '0',
   'testdb2 graph is isolated from testdb1 (separate database)');

# Cleanup
$node->safe_psql('testdb1', 'DROP EXTENSION plexaridb CASCADE');
$node->safe_psql('testdb2', 'DROP EXTENSION plexaridb CASCADE');
$node->safe_psql('postgres', 'DROP DATABASE testdb1');
$node->safe_psql('postgres', 'DROP DATABASE testdb2');

# Test 14: the extension's schema is the installer's or a superuser's.  A
# schema of that name another role created beforehand would hold the
# extension's tables -- the ones the graph store serves -- under that
# role's ownership; the install refuses it, names its owner, and installs
# nothing.
$node->safe_psql('postgres', 'CREATE DATABASE testdb3');
$node->safe_psql('testdb3', q{
    CREATE ROLE tap_schema_squatter;
    CREATE SCHEMA plexaridb AUTHORIZATION tap_schema_squatter;
});
my ($squat_rc, $squat_out, $squat_err) = $node->psql('testdb3', 'CREATE EXTENSION plexaridb');
isnt($squat_rc, 0, 'CREATE EXTENSION refuses a schema another role created beforehand');
like($squat_err, qr/belongs to role tap_schema_squatter/, 'the refusal names the schema owner');
is($node->safe_psql('testdb3',
       q{SELECT count(*) FROM pg_extension WHERE extname = 'plexaridb'}), '0',
   'nothing is installed');
$node->safe_psql('testdb3', 'DROP SCHEMA plexaridb');
$node->safe_psql('postgres', 'DROP DATABASE testdb3');
$node->safe_psql('postgres', 'DROP ROLE tap_schema_squatter');

$node->stop;
done_testing();
