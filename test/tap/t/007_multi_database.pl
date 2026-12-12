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
# The edge topology is store-backed: its writes need the shared delta pool,
# which exists only when plexaridb is preloaded (the deployment requirement).
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;

# Create two separate databases
$node->safe_psql('postgres', 'CREATE DATABASE graphdb_a');
$node->safe_psql('postgres', 'CREATE DATABASE graphdb_b');

# Install extension in both
$node->safe_psql('graphdb_a', 'CREATE EXTENSION plexaridb');
$node->safe_psql('graphdb_b', 'CREATE EXTENSION plexaridb');
# The extension installs into schema "plexaridb"; each database needs it on its
# own search_path so bare pdb_* calls resolve.  Persists across the DROP/
# re-CREATE EXTENSION cycle later in this test.
$node->safe_psql('graphdb_a',
    'ALTER DATABASE graphdb_a SET search_path = plexaridb, public');
$node->safe_psql('graphdb_b',
    'ALTER DATABASE graphdb_b SET search_path = plexaridb, public');

# === Test: the extension installed in two databases is absent from postgres ===

my $default_ext = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pg_extension WHERE extname = 'plexaridb'
});
is($default_ext, '0', 'extension not in default postgres database');

# === Test: Independent graph data in each database ===

# DB A gets a small graph
$node->safe_psql('graphdb_a', q{
    SELECT pdb_create_node(1, 'a_node', '{"db": "A"}'::jsonb);
    SELECT pdb_create_node(2, 'a_node', '{"db": "A"}'::jsonb);
    SELECT pdb_create_edge(1, 2, 'a_edge');
});

# DB B gets a different, larger graph
$node->safe_psql('graphdb_b', q{
    SELECT pdb_create_node(i, 'b_node', ('{"db": "B", "idx": ' || i || '}')::jsonb)
    FROM generate_series(1, 10) AS i
});
$node->safe_psql('graphdb_b', q{
    SELECT pdb_create_edge(i, ((i % 10) + 1), 'b_edge')
    FROM generate_series(1, 10) AS i
});

my $a_nodes = $node->safe_psql('graphdb_a', 'SELECT COUNT(*) FROM pdb_nodes');
my $b_nodes = $node->safe_psql('graphdb_b', 'SELECT COUNT(*) FROM pdb_nodes');
is($a_nodes, '2', 'DB A has 2 nodes');
is($b_nodes, '10', 'DB B has 10 nodes');

my $a_edges = $node->safe_psql('graphdb_a', 'SELECT COUNT(*) FROM pdb_edges');
my $b_edges = $node->safe_psql('graphdb_b', 'SELECT COUNT(*) FROM pdb_edges');
is($a_edges, '1', 'DB A has 1 edge');
is($b_edges, '10', 'DB B has 10 edges');

# Verify data content is isolated
my $a_type = $node->safe_psql('graphdb_a', q{
    SELECT DISTINCT node_type FROM pdb_nodes
});
is($a_type, 'a_node', 'DB A has only a_node types');

my $b_type = $node->safe_psql('graphdb_b', q{
    SELECT DISTINCT node_type FROM pdb_nodes
});
is($b_type, 'b_node', 'DB B has only b_node types');

# === Test: Algorithms work independently in each database ===

my $a_bfs = $node->safe_psql('graphdb_a', 'SELECT pdb_bfs_traversal(1, 2)');
ok(defined $a_bfs, 'BFS works in DB A');

my $b_bfs = $node->safe_psql('graphdb_b', 'SELECT pdb_bfs_traversal(1, 3)');
ok(defined $b_bfs, 'BFS works in DB B');

my $a_pr = $node->safe_psql('graphdb_a', q{
    SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 10)
});
cmp_ok($a_pr, '>=', 1, 'PageRank works in DB A');

my $b_pr = $node->safe_psql('graphdb_b', q{
    SELECT COUNT(*) FROM pdb_pagerank(0.85, 10, 10)
});
cmp_ok($b_pr, '>=', 1, 'PageRank works in DB B');

# === Test: DROP extension in one DB doesn't affect the other ===

$node->safe_psql('graphdb_a', 'DROP EXTENSION plexaridb CASCADE');

# DB B should still work fine
my $b_still_ok = $node->safe_psql('graphdb_b', 'SELECT COUNT(*) FROM pdb_nodes');
is($b_still_ok, '10', 'DB B unaffected after DROP in DB A');

my $b_bfs2 = $node->safe_psql('graphdb_b', 'SELECT pdb_bfs_traversal(1, 2)');
ok(defined $b_bfs2, 'DB B algorithms still work after DROP in DB A');

# Verify A is truly cleaned up
my $a_gone = $node->safe_psql('graphdb_a', q{
    SELECT COUNT(*) FROM pg_extension WHERE extname = 'plexaridb'
});
is($a_gone, '0', 'DB A extension is gone');

# === Test: Re-install in DB A with different data ===

$node->safe_psql('graphdb_a', 'CREATE EXTENSION plexaridb');
$node->safe_psql('graphdb_a', q{
    SELECT pdb_create_node(100, 'new_a', '{"fresh": true}'::jsonb);
});

my $a_new = $node->safe_psql('graphdb_a', 'SELECT COUNT(*) FROM pdb_nodes');
is($a_new, '1', 'DB A re-created with fresh data');

# DB B still has its own data
my $b_unchanged = $node->safe_psql('graphdb_b', 'SELECT COUNT(*) FROM pdb_nodes');
is($b_unchanged, '10', 'DB B data unchanged throughout');

# === Test: DROP DATABASE removes that database's CSR store files ===
#
# Store files are named by the database's oid (MyDatabaseId), outside the
# database's own directory, so PostgreSQL does not remove them when the
# database is dropped.  Without cleanup every dropped database would leave
# its store behind, and a store can be as large as the graph.
#
# An object-access hook on OAT_DROP unlinks them.  This is a TAP test rather
# than a pg_regress one because DROP DATABASE cannot run from inside the
# database being tested.
#
# THE HOOK REQUIRES shared_preload_libraries, and this is a real constraint
# rather than a test artefact.  _PG_init installs the hook, and _PG_init only
# runs in a backend that has LOADED the library -- DROP DATABASE runs from a
# connection to another database (usually 'postgres'), which in a
# non-preloading cluster never loads plexaridb and so never installs the
# hook.  Every deployment must preload plexaridb anyway, so the supported
# configuration is covered; this test starts a node that preloads, rather
# than asserting cleanup that a bare cluster cannot do.

my $drop_node = PostgreSQL::Test::Cluster->new('drop_cleanup');
$drop_node->init;
$drop_node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# Store mode (plexaridb.csr_wal_enabled on, the default, where the store is
# the only copy of the edges): a build publishes durably -- msync(MS_SYNC)
# and fsync before the rename, a directory fsync after.  This node sets it
# explicitly so every build takes the durable path, including across the
# restart below.  The fsync runs once per build, off the query path.
$drop_node->append_conf('postgresql.conf', "plexaridb.csr_wal_enabled = on");
# This cluster builds its stores explicitly and reads right after.  The
# janitor (the background worker that builds the store after writes) visits
# every database whose store is behind, and its pass can race the overflow
# test's own build below: the explicit build finds "another rebuild in
# progress" and skips, and the read that follows meets the overflowed
# delta.  The janitor has a TAP test of its own.
$drop_node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
# The delta's capacity, which the oversize transaction below is sized to exceed.
$drop_node->append_conf('postgresql.conf', "plexaridb.delta_capacity = 100000");
$drop_node->start;

$drop_node->safe_psql('postgres', 'CREATE DATABASE graphdb_drop');
$drop_node->safe_psql('graphdb_drop', 'CREATE EXTENSION plexaridb');

my $store_dir = $drop_node->safe_psql('graphdb_drop', q{
    SELECT CASE WHEN current_setting('plexaridb.store_directory') = ''
                THEN current_setting('data_directory') || '/pdb_csr'
                ELSE current_setting('plexaridb.store_directory')
           END
});

$drop_node->safe_psql('graphdb_drop', q{
    SET search_path = plexaridb, public, pg_catalog;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (1, 'DropTest', ARRAY['DropTest'], '{}'::jsonb),
           (2, 'DropTest', ARRAY['DropTest'], '{}'::jsonb);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (1, 1, 2, 'DropKnows');
    SELECT pdb_graph_store_build();
});

my $drop_oid = $drop_node->safe_psql('postgres',
    q{SELECT oid FROM pg_database WHERE datname = 'graphdb_drop'});

# The build wrote a store for this database. If this is 0 the rest of the
# test proves nothing, so it is asserted rather than assumed.
my @before = glob("$store_dir/plexaridb_graph_store_${drop_oid}_*");
ok(scalar(@before) > 0, 'DROP test database has a CSR store file before drop');

# A second database whose store must SURVIVE: a prefix match that was too
# loose would take out live files belonging to someone else.
$drop_node->safe_psql('postgres', 'CREATE DATABASE graphdb_keep');
$drop_node->safe_psql('graphdb_keep', 'CREATE EXTENSION plexaridb');
$drop_node->safe_psql('graphdb_keep', q{
    SET search_path = plexaridb, public, pg_catalog;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (1, 'KeepTest', ARRAY['KeepTest'], '{}'::jsonb),
           (2, 'KeepTest', ARRAY['KeepTest'], '{}'::jsonb);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (1, 1, 2, 'KeepKnows');
    SELECT pdb_graph_store_build();
});
my $keep_oid = $drop_node->safe_psql('postgres',
    q{SELECT oid FROM pg_database WHERE datname = 'graphdb_keep'});

$drop_node->safe_psql('postgres', 'DROP DATABASE graphdb_drop');

my @after = glob("$store_dir/plexaridb_graph_store_${drop_oid}_*");
is(scalar(@after), 0, 'DROP DATABASE removed that database CSR store files');

my @kept = glob("$store_dir/plexaridb_graph_store_${keep_oid}_*");
ok(scalar(@kept) > 0, 'another database CSR store survives the drop cleanup');

# The durably published store survives a clean restart and reads the same.
# This pins that the fsync path produced a complete, loadable file: a torn
# publish would fail the header check and read as "not loaded".
my $keep_reach_before = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 2), 1)});
$drop_node->restart;
my $keep_reach_after = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 2), 1)});
is($keep_reach_after, $keep_reach_before,
   'store published under csr_wal_enabled survives restart intact');

# === Test: a post-build mutation survives a CRASH without a rebuild ===
#
# At PRE_COMMIT (the transaction callback before the commit record), the
# staged delta entries are appended to the journal with an fsync, stamped
# with the writing transaction id.  On the next store load the journal
# replays into the shared-memory delta, keeping only committed transactions
# (checked in the commit log), so recovery is self-contained: load the base,
# replay the journal, serve.  Without the journal, every change since the
# last build would live only in shared memory and vanish with it.
#
# stop('immediate') is a simulated crash: no shutdown checkpoint, shared
# memory gone. The assertion runs BEFORE any rebuild -- that is the point.
$drop_node->safe_psql('graphdb_keep', q{
    SET search_path = plexaridb, public, pg_catalog;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (3, 'KeepTest', ARRAY['KeepTest'], '{}'::jsonb);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (2, 1, 3, 'KeepKnows');
});
my $reach_with_mutation = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});

$drop_node->stop('immediate');
$drop_node->start;

my $reach_after_crash = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});
is($reach_after_crash, $reach_with_mutation,
   'post-build mutation survives a crash via sidecar replay, no rebuild');

# === Test: an edge only in the delta survives a build ===
#
# A build reads edges from the old base and the committed delta, so an edge
# that exists only in the delta -- what an insert through the table access
# method produces -- moves INTO the base.  A build that read edges from a
# heap table would silently delete it: the delta discarded, the journal
# truncated, the edge gone.
#
# pdb_graph_store_delta_add with an explicit edge_id and no pdb_edges INSERT
# writes the delta the same way the table access method does.
$drop_node->safe_psql('graphdb_keep', q{
    SET search_path = plexaridb, public, pg_catalog;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (4, 'KeepTest', ARRAY['KeepTest'], '{}'::jsonb);
    SELECT pdb_graph_store_delta_add(1, 4, 'KeepKnows', 900001);
});
my $reach_delta_only = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});
# pdb_edges IS the store's row set (the topology is a pdb_graph_am table):
# an edge only in the delta is a pdb_edges row before any build, with no
# heap anywhere to be absent from.
my $heap_rows = $drop_node->safe_psql('graphdb_keep',
    q{SELECT count(*) FROM plexaridb.pdb_edges WHERE edge_id = 900001});
is($heap_rows, '1', 'the delta-only edge is a pdb_edges row (the store is the table)');

$drop_node->safe_psql('graphdb_keep',
    q{SELECT plexaridb.pdb_graph_store_build()});
my $reach_compacted = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});
is($reach_compacted, $reach_delta_only,
   'delta-only edge survives compaction into the base');

# And the compacted base holds it across a crash, with an empty delta.
$drop_node->stop('immediate');
$drop_node->start;
my $reach_final = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});
is($reach_final, $reach_delta_only,
   'compacted delta-only edge survives a crash from the base alone');

# === Test: tuple_insert end-to-end -- the TAM writes ===
#
# The table access method's (TAM's) write callback.  An INSERT into
# pdb_edges_topology stages the edge the same way every edge write does: a
# WAL record, and a journal fsync at PRE_COMMIT, with the id from
# pdb_edge_id_seq.  The edge is visible at once to reads that merge the
# delta, survives a crash through journal replay, and enters the base at
# the next build, where the TAM's own scan of the base sees it too.
# pdb_edges is that same store's row set, so the write IS a pdb_edges row
# from the start.
$drop_node->safe_psql('graphdb_keep', q{
    SET search_path = plexaridb, public, pg_catalog;
    -- The fixture inserted edges with EXPLICIT ids, bypassing the sequence.
    -- Advance it past them, as 001_schema does at install: without this the
    -- TAM insert's nextval collides with edge_id 1, and compaction refuses
    -- (an id that names two edges cannot be compacted without deleting one).
    SELECT setval('pdb_edge_id_seq',
                  (SELECT COALESCE(max(edge_id), 0) + 1 FROM pdb_edges),
                  false);
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (5, 'KeepTest', ARRAY['KeepTest'], '{}'::jsonb);
    INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
    VALUES (nextval('pdb_edge_id_seq'), 1, 5, pdb_edge_type_id('KeepTam'));
});
my $tam_heap_rows = $drop_node->safe_psql('graphdb_keep',
    q{SELECT count(*) FROM plexaridb.pdb_edges WHERE from_node = 1 AND to_node = 5});
is($tam_heap_rows, '1', 'TAM insert is a pdb_edges row (the store is the table)');
my $tam_scan_live = $drop_node->safe_psql('graphdb_keep',
    q{SELECT count(*) FROM plexaridb.pdb_edges_topology WHERE from_node = 1 AND to_node = 5});
is($tam_scan_live, '1',
   'TAM-inserted edge is a row before any compaction (the delta under the scan snapshot)');

my $reach_tam = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});

$drop_node->stop('immediate');
$drop_node->start;
my $reach_tam_crash = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});
is($reach_tam_crash, $reach_tam,
   'TAM-inserted edge survives a crash via sidecar replay');

$drop_node->safe_psql('graphdb_keep',
    q{SELECT plexaridb.pdb_graph_store_build()});
my $tam_scan = $drop_node->safe_psql('graphdb_keep',
    q{SELECT count(*) FROM plexaridb.pdb_edges_topology WHERE from_node = 1 AND to_node = 5});
is($tam_scan, '1',
   'TAM-inserted edge appears in the TAM own scan after compaction');

# === Test: tuple_delete -- staged DEL, visible at once, crash-durable ===
#
# A DELETE through the TAM resolves the base tuple id (TID) to the edge's
# id and stages a delete entry the same way, committed at PRE_COMMIT.  Reads
# that merge the delta apply delete entries, so the edge vanishes from them
# at once; the journal makes the delete survive a crash; the next build
# removes the edge from the base.
my $reach_before_del = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});
$drop_node->safe_psql('graphdb_keep', q{
    SET search_path = plexaridb, public, pg_catalog;
    DELETE FROM pdb_edges_topology WHERE from_node = 1 AND to_node = 5;
});
my $reach_after_del = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});
is($reach_after_del, $reach_before_del - 1,
   'TAM DELETE removes the edge from reads immediately via the delta merge');

# The delete survives a crash BEFORE a build: journal replay applies it again.
$drop_node->stop('immediate');
$drop_node->start;
my $reach_del_crash = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});
is($reach_del_crash, $reach_after_del,
   'the staged DELETE survives a crash via sidecar replay');

# And the build removes the edge from the base for good.
$drop_node->safe_psql('graphdb_keep',
    q{SELECT plexaridb.pdb_graph_store_build()});
my $tam_scan_after_del = $drop_node->safe_psql('graphdb_keep',
    q{SELECT count(*) FROM plexaridb.pdb_edges_topology WHERE from_node = 1 AND to_node = 5});
is($tam_scan_after_del, '0',
   'the deleted edge is gone from the base after compaction');

# === Test: tuple_update -- old edge ends, a new identity begins ===
#
# An UPDATE through the TAM is a DELETE plus an INSERT by edge id: the base
# does not change between builds and the delta only appends, so there is no
# row to change in place.  What the start node reaches must move with the
# endpoint.
$drop_node->safe_psql('graphdb_keep', q{
    SET search_path = plexaridb, public, pg_catalog;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (6, 'KeepTest', ARRAY['KeepTest'], '{}'::jsonb),
           (7, 'KeepTest', ARRAY['KeepTest'], '{}'::jsonb);
    INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
    VALUES (nextval('pdb_edge_id_seq'), 1, 6, pdb_edge_type_id('KeepTam'));
    SELECT pdb_graph_store_build();
});
my $reach_pre_upd = $drop_node->safe_psql('graphdb_keep',
    q{SELECT array_length(plexaridb.pdb_graph_store_bfs(1, 1), 1)});

$drop_node->safe_psql('graphdb_keep', q{
    SET search_path = plexaridb, public, pg_catalog;
    UPDATE pdb_edges_topology SET to_node = 7 WHERE from_node = 1 AND to_node = 6;
});
my $sees_new = $drop_node->safe_psql('graphdb_keep',
    q{SELECT (7 = ANY(plexaridb.pdb_graph_store_bfs(1, 1)))::int});
my $sees_old = $drop_node->safe_psql('graphdb_keep',
    q{SELECT (6 = ANY(plexaridb.pdb_graph_store_bfs(1, 1)))::int});
is("$sees_new/$sees_old", '1/0',
   'UPDATE retargets the edge immediately: new endpoint reachable, old not');

$drop_node->safe_psql('graphdb_keep',
    q{SELECT plexaridb.pdb_graph_store_build()});
my $post_upd = $drop_node->safe_psql('graphdb_keep', q{
    SELECT count(*) FROM plexaridb.pdb_edges_topology WHERE from_node = 1 AND to_node = 7});
my $post_old = $drop_node->safe_psql('graphdb_keep', q{
    SELECT count(*) FROM plexaridb.pdb_edges_topology WHERE from_node = 1 AND to_node = 6});
is("$post_upd/$post_old", '1/0',
   'the retargeted edge compacts into the base; the old one does not');

# === Test: bulk_edge_insert STAGES in store mode ===
#
# plexaridb.bulk_edge_insert does not skip the delta in store mode: the
# delta and its journal are the only copy of the write until the next build,
# so a bulk insert stages like any other.  Refusing bulk mode outright would
# break the internal loaders (mapped graphs, property-graph DDL) that set
# it.  Staging stays in the writing backend until PRE_COMMIT, so it takes no
# shared lock per row.
$drop_node->safe_psql('graphdb_keep', q{
    SET search_path = plexaridb, public, pg_catalog;
    SET plexaridb.bulk_edge_insert = 'on';
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (8, 'KeepTest', ARRAY['KeepTest'], '{}'::jsonb);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (900100, 1, 8, 'KeepKnows');
});
my $bulk_staged = $drop_node->safe_psql('graphdb_keep',
    q{SELECT (8 = ANY(plexaridb.pdb_graph_store_bfs(1, 1)))::int});
is($bulk_staged, '1',
   'bulk-mode insert stages in store mode: edge visible before any rebuild');

# A transaction larger than the shared-memory delta SUCCEEDS: that buffer
# holds what fits, and the journal file holds every entry it dropped.  Reads
# that need the dropped entries refuse until the next build, which reads the
# journal and loses nothing.  A storage engine must not refuse ordinary DML
# for its size.  60,000 edges stage 120,000 entries (each edge is entered
# once per direction) against a capacity of 100,000.
$drop_node->safe_psql('graphdb_keep', q{
    SET search_path = plexaridb, public, pg_catalog;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 1000 + g, 'KeepBig', ARRAY['KeepBig'], '{}'::jsonb
    FROM generate_series(1, 60000) g;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 910000 + g, 1000 + g, 1000 + ((g % 60000) + 1), 'KeepBig'
    FROM generate_series(1, 60000) g;
});
my $overflowed = $drop_node->safe_psql('graphdb_keep',
    q{SELECT (dropped_count > 0)::int FROM plexaridb.pdb_graph_store_health()});
is($overflowed, '1', 'the oversize transaction overflowed the shmem cache');

$drop_node->safe_psql('graphdb_keep',
    q{SELECT plexaridb.pdb_graph_store_build()});
my $big_reach = $drop_node->safe_psql('graphdb_keep',
    q{SELECT (2001 = ANY(plexaridb.pdb_graph_store_bfs(2000, 1)))::int});
my $big_state = $drop_node->safe_psql('graphdb_keep',
    q{SELECT dropped_count || '/' || delta_pending FROM plexaridb.pdb_graph_store_health()});
is("$big_reach/$big_state", '1/0/0',
   'file-sourced compaction recovers every dropped entry: nothing lost');

$drop_node->safe_psql('graphdb_keep', 'DROP EXTENSION plexaridb CASCADE');
$drop_node->safe_psql('postgres', 'DROP DATABASE graphdb_keep');
$drop_node->stop;

# Cleanup
$node->safe_psql('graphdb_a', 'DROP EXTENSION plexaridb CASCADE');
$node->safe_psql('graphdb_b', 'DROP EXTENSION plexaridb CASCADE');
$node->safe_psql('postgres', 'DROP DATABASE graphdb_a');
$node->safe_psql('postgres', 'DROP DATABASE graphdb_b');

$node->stop;
done_testing();
