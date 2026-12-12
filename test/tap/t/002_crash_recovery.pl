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
use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;
use File::Copy qw(copy);

my $node = PostgreSQL::Test::Cluster->new('primary');
$node->init;
# Keep fsync and full-page writes on, as a production cluster would, so
# the crash below tests the recovery a real deployment gets.
$node->append_conf('postgresql.conf', 'fsync = on');
$node->append_conf('postgresql.conf', 'full_page_writes = on');
# The edge topology is store-backed: its rows live in the graph store, whose
# shared delta pool and WAL resource manager exist only when plexaridb is
# preloaded.  Recovery of those rows -- the point of this test -- replays the
# store's own WAL records, which only a registered resource manager can.
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor (the background worker that builds the store after writes)
# has a TAP test of its own: a build of its own beside this test's explicit
# builds would skip them with a NOTICE (check-tap-janitor.sh holds every
# store-building TAP test to this).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
# The extension installs into schema "plexaridb"; put it on the search_path so
# bare pdb_* calls resolve in every (new-session) safe_psql / background_psql.
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# === Test: Committed data survives crash ===

# Create graph data
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(1, 'person', '{"name": "Alice"}'::jsonb);
    SELECT pdb_create_node(2, 'person', '{"name": "Bob"}'::jsonb);
    SELECT pdb_create_node(3, 'person', '{"name": "Charlie"}'::jsonb);
    SELECT pdb_create_edge(1, 2, 'knows');
    SELECT pdb_create_edge(2, 3, 'knows');
    SELECT pdb_create_edge(1, 3, 'knows');
});

my $pre_crash_nodes = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
my $pre_crash_edges = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_edges');
is($pre_crash_nodes, '3', 'pre-crash: 3 nodes exist');
is($pre_crash_edges, '3', 'pre-crash: 3 edges exist');

# Crash the server with SIGKILL
$node->kill9;

# Restart and verify recovery
start_after_crash($node);

my $post_crash_nodes = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
my $post_crash_edges = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_edges');
is($post_crash_nodes, '3', 'post-crash: 3 nodes recovered');
is($post_crash_edges, '3', 'post-crash: 3 edges recovered');

# Verify actual data content
my $alice = $node->safe_psql('postgres', q{
    SELECT node_type FROM pdb_nodes WHERE node_id = 1
});
is($alice, 'person', 'post-crash: node data intact');

# === Test: Uncommitted transaction rolls back on crash ===

# Start a transaction that won't be committed
my $bg_psql = $node->background_psql('postgres');
$bg_psql->query_safe('BEGIN');
$bg_psql->query_safe(q{
    SELECT pdb_create_node(100, 'phantom', '{"status": "uncommitted"}'::jsonb)
});
# Don't commit — crash the server
$bg_psql->quit;

$node->kill9;
start_after_crash($node);

my $phantom = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_nodes WHERE node_id = 100
});
is($phantom, '0', 'uncommitted node rolled back after crash');

# Committed data still intact
my $still_there = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
is($still_there, '3', 'committed data still intact after uncommitted crash');

# === Test: a property version survives a crash; an uncommitted one does not ===
# The version's bytes live in the blob log, a file beside the journal
# segment, fsynced before the journal entry that names them.
my $eid = $node->safe_psql('postgres',
    "SELECT edge_id FROM pdb_edges WHERE from_node = 1 AND to_node = 2");
$node->safe_psql('postgres',
    "SELECT pdb_edge_props_write($eid, '{\"since\": 2019}'::jsonb, 0.25)");
$bg_psql = $node->background_psql('postgres');
$bg_psql->query_safe('BEGIN');
$bg_psql->query_safe("SELECT pdb_edge_props_write($eid, '{\"since\": 1999}'::jsonb)");
$bg_psql->quit;
$node->kill9;
start_after_crash($node);
is($node->safe_psql('postgres', "SELECT pdb_edge_props_read($eid)::text"),
   '{"since": 2019}', 'post-crash: the committed property version is served');
is($node->safe_psql('postgres', "SELECT pdb_edge_props_weight($eid)"),
   '0.25', 'post-crash: and its weight');
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($node->safe_psql('postgres', "SELECT pdb_edge_props_read($eid)::text"),
   '{"since": 2019}', 'the rebuild folds the version into the base');

# The same road for a node's version: one blob log, one journal, one WAL
# record kind -- so a crash proves both or neither.
$node->safe_psql('postgres',
    "SELECT pdb_node_props_write(1, '{\"n\": \"kept\"}'::jsonb)");
$bg_psql = $node->background_psql('postgres');
$bg_psql->query_safe('BEGIN');
$bg_psql->query_safe("SELECT pdb_node_props_write(1, '{\"n\": \"lost\"}'::jsonb)");
$bg_psql->quit;
$node->kill9;
start_after_crash($node);
is($node->safe_psql('postgres', "SELECT pdb_node_props_read(1)::text"),
   '{"n": "kept"}', 'post-crash: the committed node version is served');
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($node->safe_psql('postgres', "SELECT pdb_node_props_read(1)::text"),
   '{"n": "kept"}', 'the rebuild folds the node version into the base');
# At least this node's: the section's count covers every node payload the
# build carried, which this test does not pin, so it checks for one or more.
ok($node->safe_psql('postgres',
       "SELECT (regexp_match(pdb_graph_store_info(), 'node_payload=(\\d+)'))[1]::int >= 1")
   eq 't', 'and the base carries the node payload section');

# === Test: Post-recovery algorithms work correctly ===

# BFS should work
my $bfs = $node->safe_psql('postgres', q{
    SELECT pdb_bfs_traversal(1, 2)
});
ok(defined $bfs && length($bfs) > 0, 'BFS works after crash recovery');

# PageRank should work
my $pr = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 10)
});
cmp_ok($pr, '>=', 1, 'PageRank works after crash recovery');

# Shortest path should work
my $path = $node->safe_psql('postgres', q{
    SELECT pdb_find_shortest_path(1, 3)
});
ok(defined $path, 'shortest path works after crash recovery');

# === Test: Multiple crash/recovery cycles ===

for my $cycle (1..3) {
    # Add data
    my $nid = 10 + $cycle;
    $node->safe_psql('postgres', qq{
        SELECT pdb_create_node($nid, 'cycle_test', '{"cycle": $cycle}'::jsonb)
    });

    # Crash and recover
    $node->kill9;
    start_after_crash($node);

    # Verify data persists
    my $check = $node->safe_psql('postgres', qq{
        SELECT COUNT(*) FROM pdb_nodes WHERE node_id = $nid
    });
    is($check, '1', "crash/recovery cycle $cycle: node $nid persists");
}

# Final verification: all data from all cycles present
my $final_count = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
is($final_count, '6', 'all nodes present after 3 crash/recovery cycles (3 original + 3 cycle)');

# Extension still fully functional
my $ext_ok = $node->safe_psql('postgres', q{
    SELECT extversion = plexaridb.pdb_version() FROM pg_extension WHERE extname = 'plexaridb'
});
is($ext_ok, 't', 'extension intact after multiple crash cycles');

# === Test: an empty build still records where the journal stands ===
#
# With the store as the table's storage, the base is also where the journal
# position lives: without a base, a replay starts at the journal's first entry and brings the whole
# history back into a buffer the build had just emptied.  Store mode publishes
# the empty base it builds, so an insert after it, and a crash after that,
# recover exactly that insert -- and a fresh session sees no replayed delta.
$node->safe_psql('postgres', q{
    SET search_path = plexaridb, public, pg_catalog;
    DELETE FROM pdb_edges;
    DELETE FROM pdb_nodes;
});
is($node->safe_psql('postgres', 'SELECT plexaridb.pdb_graph_store_build()'), 'f',
   'empty build: nothing compacted');
is($node->safe_psql('postgres', 'SELECT loaded FROM plexaridb.pdb_graph_store_health()'), 't',
   'empty build: the empty base is published and loads');
$node->safe_psql('postgres', q{
    SET search_path = plexaridb, public, pg_catalog;
    SELECT pdb_create_node(31, 'person', '{}'::jsonb);
    SELECT pdb_create_node(32, 'person', '{}'::jsonb);
    SELECT pdb_create_edge(31, 32, 'knows');
});
$node->kill9;
start_after_crash($node);
is($node->safe_psql('postgres', 'SELECT count(*) FROM plexaridb.pdb_edges'), '1',
   'empty build, insert, crash: the insert is recovered from the journal');
# Only it: the two node adds and the edge's two directed entries (the nodes
# are store rows, so a node write is a delta entry too).  Replaying the
# history before the empty base would bring back more.
is($node->safe_psql('postgres', 'SELECT delta_pending FROM plexaridb.pdb_graph_store_health()'), '4',
   'and only it: the history before the empty base is not replayed');
$node->safe_psql('postgres', q{
    SET search_path = plexaridb, public, pg_catalog;
    DELETE FROM pdb_edges;
    DELETE FROM pdb_nodes;
    SELECT pdb_create_node(1, 'person', '{"name": "Alice"}'::jsonb);
    SELECT pdb_create_node(2, 'person', '{"name": "Bob"}'::jsonb);
    SELECT pdb_create_node(3, 'person', '{"name": "Charlie"}'::jsonb);
});

# === Test: a torn store base is refused, and base backup + journal recovers ===
#
# The edge topology's rows live in the CSR store: the base file is the
# table's storage, published whole (fsync, then rename), and every change
# since the base is in the WAL-logged journal.  A torn base is therefore not
# a cache to rebuild from the heap -- there is no heap -- it is storage
# damage, and the only correct answers are "refuse" and "restore".  Both are
# pinned here: a read of a torn base fails closed (an error naming the file,
# never a count of 0 for the ten rows), and putting the base back from a
# copy taken earlier, a base backup, recovers every row, including the one
# written after the copy, which only the journal holds.
#
# Truncation rather than kill -9: a SIGKILL leaves the page cache to flush and
# the store usually survives intact, which tests nothing. A torn write is the
# case that matters.
$node->safe_psql('postgres', q{
    SET search_path = plexaridb, public, pg_catalog;
    DELETE FROM pdb_edges WHERE edge_type = 'CrashKnows';
    DELETE FROM pdb_nodes WHERE node_type = 'CrashNode';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 924000 + g, 'CrashNode', ARRAY['CrashNode'], '{}'::jsonb
    FROM generate_series(1, 20) g;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 924000 + g, 924001, 924001 + g, 'CrashKnows'
    FROM generate_series(1, 10) g;
    SELECT pdb_graph_store_build();
});
my $reach_before = $node->safe_psql('postgres',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(924001, 2), 1)});
is($reach_before, '11', 'CSR traversal works before corruption');

# The store file is keyed by the database's oid (MyDatabaseId).  Truncating
# another database's file would leave this one's store whole, and the reads
# below would pass for the wrong reason.
my $db_oid = $node->safe_psql('postgres',
    q{SELECT oid FROM pg_database WHERE datname = current_database()});
my $data_dir = $node->safe_psql('postgres', q{SHOW data_directory});
my $store = "$data_dir/pdb_csr/plexaridb_graph_store_${db_oid}_1.bin";
ok(-f $store, 'CSR store file exists at the expected path');

# The base backup: a copy of the base as published.  One more edge after
# it lives only in the journal.
my $backup = "$store.backup";
copy($store, $backup) or die "cannot copy $store: $!";
$node->safe_psql('postgres', q{
    INSERT INTO plexaridb.pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (924011, 924001, 924012, 'CrashKnows')});
my $crash_edges = q{SELECT count(*) FROM plexaridb.pdb_edges WHERE edge_type = 'CrashKnows'};
is($node->safe_psql('postgres', $crash_edges), '11',
   'the post-backup edge is visible before corruption');

$node->stop;
{
    my $sz = -s $store;
    open(my $fh, '+<', $store) or die "cannot open $store: $!";
    truncate($fh, int($sz / 2)) or die "cannot truncate: $!";
    close($fh);
}
$node->start;

# Fail closed: the torn base is refused, never read as zero rows.
my ($rc, $out, $err) = $node->psql('postgres', $crash_edges);
isnt($rc, 0, 'torn base: the read is refused');
like($err, qr/graph store base .* is unreadable/, 'torn base: the error names the file');

# Restore the base from the copy; the journal supplies what followed.
$node->stop;
copy($backup, $store) or die "cannot restore $store: $!";
$node->start;
is($node->safe_psql('postgres', $crash_edges), '11',
   'restored base + journal: every edge is back, including the post-backup one');
is($node->safe_psql('postgres',
       q{SELECT count(*) FROM plexaridb.pdb_edges WHERE from_node = 924001 AND edge_type = 'CrashKnows'}),
   '11', 'restored base + journal: the topology is whole');

$node->safe_psql('postgres', q{
    SET search_path = plexaridb, public, pg_catalog;
    DELETE FROM pdb_edges WHERE edge_type = 'CrashKnows';
    DELETE FROM pdb_nodes WHERE node_type = 'CrashNode';
    SELECT pdb_graph_store_build();
});
$node->stop;

# === Test: DROP EXTENSION takes the store with it ===
#
# The topology's rows have no home but the store, so the extension's drop
# must remove this database's store files -- at COMMIT, since the drop can
# roll back.  A store left behind would outlive the extension: the next
# CREATE EXTENSION would adopt its orphan edges and fail its own foreign key
# on them, since their nodes went with the dropped tables.
$node->start;
$node->safe_psql('postgres', q{
    SET search_path = plexaridb, public, pg_catalog;
    SELECT pdb_create_node(2001, 'DropNode', '{}'::jsonb);
    SELECT pdb_create_node(2002, 'DropNode', '{}'::jsonb);
    SELECT pdb_create_edge(2001, 2002, 'DropKnows');
});
my $store_glob = "$data_dir/pdb_csr/plexaridb_graph_store_${db_oid}_*";
my $store_files = sub { my @f = glob($store_glob); return scalar @f; };
ok($store_files->() > 0, 'store files exist before DROP EXTENSION');
$node->safe_psql('postgres', q{
    BEGIN;
    DROP EXTENSION plexaridb CASCADE;
    ROLLBACK;
});
ok($store_files->() > 0, 'a rolled-back DROP EXTENSION leaves the store in place');
is($node->safe_psql('postgres', q{SELECT count(*) FROM plexaridb.pdb_edges WHERE edge_type = 'DropKnows'}),
   '1', 'and its rows still read');

# The drop arms the store's removal at the level it ran in, and every way a
# subtransaction undoes it disarms it: the store, and its rows, stay.
my %drop_forms = (
    'ROLLBACK TO the savepoint the drop ran in' => q{
        BEGIN;
        SAVEPOINT s;
        DROP EXTENSION plexaridb CASCADE;
        ROLLBACK TO s;
        COMMIT;
    },
    'a PL/pgSQL exception block' => q{
        DO $$ BEGIN
            BEGIN
                DROP EXTENSION plexaridb CASCADE;
                RAISE EXCEPTION 'undo the drop';
            EXCEPTION WHEN raise_exception THEN NULL;
            END;
        END $$;
    },
    'a released inner savepoint, then the outer rolled back' => q{
        BEGIN;
        SAVEPOINT a;
        SAVEPOINT b;
        DROP EXTENSION plexaridb CASCADE;
        RELEASE b;
        ROLLBACK TO a;
        COMMIT;
    },
    'dropped at the outer level, an inner savepoint rolled back, then the outer' => q{
        BEGIN;
        SAVEPOINT a;
        DROP EXTENSION plexaridb CASCADE;
        SAVEPOINT b;
        ROLLBACK TO b;
        ROLLBACK TO a;
        COMMIT;
    },
);
for my $form (sort keys %drop_forms) {
    $node->safe_psql('postgres', $drop_forms{$form});
    ok($store_files->() > 0, "DROP EXTENSION undone by $form: the store files stay");
    is($node->safe_psql('postgres',
           q{SELECT count(*) FROM plexaridb.pdb_edges WHERE edge_type = 'DropKnows'}),
       '1', "DROP EXTENSION undone by $form: the rows still read");
}

$node->safe_psql('postgres', 'DROP EXTENSION plexaridb CASCADE');
is($store_files->(), 0, 'a committed DROP EXTENSION removes the store files');
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
is($node->safe_psql('postgres', 'SELECT count(*) FROM plexaridb.pdb_edges'), '0',
   'CREATE EXTENSION after the drop starts from an empty topology');
$node->stop;

# === Test: a cluster that does NOT preload plexaridb refuses the write ===
#
# Without the preload there is no shared delta pool, and the store-backed
# tables -- the topology and the nodes -- have no other home for a row.  A
# write staged anyway would be dropped at commit with a WARNING: committed
# edges silently lost.  The refusal must come at the write, name the fix, and
# leave nothing half-written.  The edge is written raw: pdb_create_edge
# checks its endpoints first, and this cluster can hold no node.
my $bare = PostgreSQL::Test::Cluster->new('bare');
$bare->init;
$bare->start;
$bare->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$bare->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');
($rc, $out, $err) = $bare->psql('postgres',
    q{SELECT pdb_create_node(1, 'person', '{"name": "Alice"}'::jsonb)});
isnt($rc, 0, 'no preload: a store-backed node write is refused');
like($err, qr/shared_preload_libraries/, 'no preload: the node refusal names the fix');
($rc, $out, $err) = $bare->psql('postgres',
    q{INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (1, 1, 2, 'knows')});
isnt($rc, 0, 'no preload: a store-backed edge write is refused');
like($err, qr/shared_preload_libraries/, 'no preload: the error names the fix');
is($bare->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes'), '0',
   'no preload: no node was written');
is($bare->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_edges'), '0',
   'no preload: nothing was written and nothing silently dropped');
$bare->stop;

done_testing();
