# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A copy of a template that holds a graph refuses its first write, not only
# its first read.
#
# CREATE DATABASE ... TEMPLATE copies the template's tables but none of its
# store files, and the graph's topology lives only in those files, so the
# copy has lost the graph.  The lost-store check (graph_store.c) refuses
# when the node or relationship counts say a graph exists and no store
# file does.  A write's staged changes create the store's journal at
# commit, and from then on the check would pass on "a store file exists":
# every store-served answer would silently miss the template's graph.  So
# the check runs when a read maps the store and again when a write first
# stages a change.
#
# Every write form below refuses and leaves no store file behind.  With
# plexaridb.debug_lost_store_at_staging on, the read path does not judge,
# so the refusal shown is the staging judgement's own.  A copy of a
# template with no graph still takes its first write, with or without
# that switch: the write's own count rows are not taken for the
# template's.  A template whose nodes carry no label has no node counts;
# its relationship counts still refuse a copy.  A template of unlabelled
# nodes with no relationship is in no count: that gap is a TODO test.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('lost_first_write');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# No janitor: the only store files are the ones the statements below make.
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

my $set_path = sub {
    my ($db) = @_;
    $node->safe_psql('postgres',
        "ALTER DATABASE $db SET search_path = plexaridb, public, pg_catalog");
};

# The store files a database has in the store directory.
my $store_files = sub {
    my ($db) = @_;
    return $node->safe_psql('postgres', qq{
        SELECT count(*) FROM pg_ls_dir('pdb_csr') f, pg_database d
         WHERE d.datname = '$db'
           AND f LIKE 'plexaridb_graph_store_' || d.oid || '_%'});
};

# lw_t holds a graph, built: 50 labelled nodes and 50 relationships.
$node->safe_psql('postgres', 'CREATE DATABASE lw_t');
$node->safe_psql('lw_t', 'CREATE EXTENSION plexaridb');
$set_path->('lw_t');
$node->safe_psql('lw_t', q{
    SELECT count(pdb_create_node(i, 'LW', '{}'::jsonb)) FROM generate_series(1, 50) i;
    SELECT count(pdb_create_edge(i, (i % 50) + 1, 'R')) FROM generate_series(1, 50) i;
    SELECT pdb_graph_store_build() IS NOT NULL});

# Each first write in a fresh copy of lw_t.
my @writes = (
    [ 'a node INSERT',
      q{INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
        VALUES (1001, 'LW', '{}', ARRAY['LW'])} ],
    [ 'pdb_create_node', q{SELECT pdb_create_node(1001, 'LW', '{}'::jsonb)} ],
    [ 'a Cypher CREATE', q{SELECT * FROM pdb_cypher('CREATE (n:LW {k: 1})')} ],
    [ 'a node UPDATE', q{UPDATE pdb_nodes SET properties = '{"a": 1}' WHERE node_id = 1} ],
    [ 'a node DELETE', q{DELETE FROM pdb_nodes WHERE node_id = 3} ],
    [ 'a relationship INSERT',
      q{INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (1, 2, 'R')} ],
    [ 'pdb_create_edge', q{SELECT pdb_create_edge(1, 5, 'R')} ],
    [ 'a relationship UPDATE', q{UPDATE pdb_edges SET weight = 2 WHERE from_node = 1} ],
);

my $i = 0;
for my $w (@writes)
{
    my ($what, $sql) = @$w;
    my $db = 'lw_c' . $i++;
    $node->safe_psql('postgres', "CREATE DATABASE $db TEMPLATE lw_t");
    $set_path->($db);
    my ($rc, $out, $err) = $node->psql($db, $sql);
    like($err, qr/the graph store of database "$db" is missing/,
         "$what as a copy's first statement refuses: the store is missing");
    is($store_files->($db), '0', "and leaves no store file behind ($what)");
    ($rc, $out, $err) = $node->psql($db, 'SELECT count(*) FROM pdb_edges_topology');
    like($err, qr/the graph store of database "$db" is missing/,
         "so the next read refuses too ($what)");
    # A database holds a slot of the store's shared pool until dropped.
    $node->safe_psql('postgres', "DROP DATABASE $db");
}

# The same with the empty first base switched off.
$node->safe_psql('postgres', 'CREATE DATABASE lw_off TEMPLATE lw_t');
$set_path->('lw_off');
my ($rc_off, $out_off, $err_off) = $node->psql('lw_off', q{
    SET plexaridb.store_first_base = off;
    SELECT pdb_create_edge(1, 5, 'R')});
like($err_off, qr/the graph store of database "lw_off" is missing/,
     'with no empty first base, a first relationship write still refuses');
is($store_files->('lw_off'), '0', 'and leaves no store file behind');

# The staging judgement alone: the read path does not judge, so each write
# reaches its first staged change with nothing judged.  The copy then reads
# as an empty store, so only a write that creates something stages: an
# UPDATE or a DELETE finds no row.
my @creating = (
    [ 'a node INSERT', $writes[0][1] ],
    [ 'pdb_create_node', $writes[1][1] ],
    [ 'a Cypher CREATE', $writes[2][1] ],
    [ 'a Cypher CREATE of a relationship',
      q{SELECT * FROM pdb_cypher('CREATE (a:LW {k: 1})-[:R]->(b:LW {k: 2})')} ],
);
my $i_s = 0;
for my $w (@creating)
{
    my ($what, $sql) = @$w;
    my $db = 'lw_s' . $i_s++;
    $node->safe_psql('postgres', "CREATE DATABASE $db TEMPLATE lw_t");
    $set_path->($db);
    my ($rc, $out, $err) = $node->psql($db,
        "SET plexaridb.debug_lost_store_at_staging = on;\n$sql");
    like($err, qr/the graph store of database "$db" is missing/,
         "$what, judged at its staging alone, refuses");
    is($store_files->($db), '0', "and leaves no store file behind (staging, $what)");
    $node->safe_psql('postgres', "DROP DATABASE $db");
}

# lw_e has the extension and no graph: a copy takes its first write.
$node->safe_psql('postgres', 'CREATE DATABASE lw_e');
$node->safe_psql('lw_e', 'CREATE EXTENSION plexaridb');
$set_path->('lw_e');
my $empty_copy_writes = q{
    SELECT count(pdb_create_node(i, 'LW', '{}'::jsonb)) FROM generate_series(1, 3) i;
    SELECT count(pdb_create_edge(1, 2, 'R'));
    SELECT count(*) FROM pdb_nodes;
    SELECT count(*) FROM pdb_edges_topology};
$node->safe_psql('postgres', 'CREATE DATABASE lw_ec TEMPLATE lw_e');
$set_path->('lw_ec');
is($node->safe_psql('lw_ec', $empty_copy_writes), "3\n1\n3\n1",
   'a copy of a template with no graph takes its first write and reads it back');
# And judged at staging alone, in one transaction, where the counts its own
# first statements wrote are visible to the staging of its later ones.
$node->safe_psql('postgres', 'CREATE DATABASE lw_es TEMPLATE lw_e');
$set_path->('lw_es');
is($node->safe_psql('lw_es', qq{
       SET plexaridb.debug_lost_store_at_staging = on;
       BEGIN;
       $empty_copy_writes;
       COMMIT}),
   "3\n1\n3\n1",
   'judged at staging alone, a copy of an empty template takes its writes');

# lw_u holds a graph whose nodes carry no label: no node counts, but its
# relationships are counted.
$node->safe_psql('postgres', 'CREATE DATABASE lw_u');
$node->safe_psql('lw_u', 'CREATE EXTENSION plexaridb');
$set_path->('lw_u');
$node->safe_psql('lw_u', q{
    INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
    SELECT i, 'x', '{}', ARRAY[]::text[] FROM generate_series(1, 20) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT i, (i % 20) + 1, 'R' FROM generate_series(1, 20) i;
    SELECT pdb_graph_store_build() IS NOT NULL});
is($node->safe_psql('lw_u', q{
       SELECT (SELECT count(*) FROM pdb_label_count_base) || '/' ||
              (SELECT count(*) FROM pdb_label_count_deltas) || '/' ||
              (SELECT count(*) FROM pdb_edges_topology)}),
   '0/0/20', 'a graph of unlabelled nodes has no node counts');
$node->safe_psql('postgres', 'CREATE DATABASE lw_uc TEMPLATE lw_u');
$set_path->('lw_uc');
my ($rc_u, $out_u, $err_u) = $node->psql('lw_uc', 'SELECT count(*) FROM pdb_edges_topology');
like($err_u, qr/the graph store of database "lw_uc" is missing/,
     'a copy of it refuses its first read, on the relationship counts');
$node->safe_psql('postgres', 'CREATE DATABASE lw_us TEMPLATE lw_u');
$set_path->('lw_us');
($rc_u, $out_u, $err_u) = $node->psql('lw_us', q{
    SET plexaridb.debug_lost_store_at_staging = on;
    SELECT pdb_create_node(1001, 'LW', '{}'::jsonb)});
like($err_u, qr/the graph store of database "lw_us" is missing/,
     'and its first write, judged at staging alone');

# lw_n holds only unlabelled nodes, no relationship: in no count the check
# reads.  A copy reads an empty graph with no error; closing that needs a
# record of the store that a count cannot give, which is not made yet.
$node->safe_psql('postgres', 'CREATE DATABASE lw_n');
$node->safe_psql('lw_n', 'CREATE EXTENSION plexaridb');
$set_path->('lw_n');
$node->safe_psql('lw_n', q{
    INSERT INTO pdb_nodes (node_id, node_type, properties, node_labels)
    SELECT i, 'x', '{}', ARRAY[]::text[] FROM generate_series(1, 20) i;
    SELECT pdb_graph_store_build() IS NOT NULL});
is($node->safe_psql('lw_n', 'SELECT count(*) FROM pdb_nodes'), '20',
   'a template of 20 unlabelled nodes and no relationship');
$node->safe_psql('postgres', 'CREATE DATABASE lw_nc TEMPLATE lw_n');
$set_path->('lw_nc');
my ($rc_n, $out_n, $err_n) = $node->psql('lw_nc', 'SELECT count(*) FROM pdb_nodes');
TODO:
{
    local $TODO = 'unlabelled nodes with no relationship are in no count the check reads';
    like($err_n, qr/the graph store of database "lw_nc" is missing/,
         'a copy of it refuses its first read');
}
is($out_n, '0', 'the copy reads no node and raises nothing: the counts are its only signal');

# A statement earlier in the writing transaction that rewrites the count
# rows must not hide the template's counts from the write.  lw_f's counts
# are pending deltas (its writes ran under REPEATABLE READ, where a
# writer's commit does not fold them), so an explicit compaction in the
# copy deletes the deltas and writes the base in the transaction that then
# writes: the counts are read as they stood before that transaction.
$node->safe_psql('postgres', 'CREATE DATABASE lw_f');
$node->safe_psql('lw_f', 'CREATE EXTENSION plexaridb');
$set_path->('lw_f');
$node->safe_psql('lw_f', q{
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    SELECT count(pdb_create_node(i, 'LW', '{}'::jsonb)) FROM generate_series(1, 50) i;
    SELECT count(pdb_create_edge(i, (i % 50) + 1, 'R')) FROM generate_series(1, 50) i;
    COMMIT});
is($node->safe_psql('lw_f', q{
       SELECT (SELECT count(*) FROM pdb_label_count_base) || '/' ||
              (SELECT count(*) FROM pdb_label_count_deltas) || '/' ||
              (SELECT count(*) FROM pdb_edge_type_count_deltas)}),
   '0/1/50', 'a template whose counts are pending deltas');
for my $staging_only (0, 1)
{
    my $db = $staging_only ? 'lw_fs' : 'lw_fc';
    my $how = $staging_only ? ', judged at staging alone' : '';
    $node->safe_psql('postgres', "CREATE DATABASE $db TEMPLATE lw_f");
    $set_path->($db);
    my ($rc, $out, $err) = $node->psql($db,
        ($staging_only ? "SET plexaridb.debug_lost_store_at_staging = on;\n" : '') . q{
        BEGIN;
        SELECT pdb_count_store_compact() > 0 AS compacted;
        SELECT pdb_create_node(1001, 'LW', '{}'::jsonb);
        COMMIT});
    like($out, qr/^t/, "the compaction in the copy rewrites the counts$how");
    like($err, qr/the graph store of database "$db" is missing/,
         "a write after it in the same transaction still refuses$how");
    is($store_files->($db), '0', "and leaves no store file behind (compaction$how)");
    $node->safe_psql('postgres', "DROP DATABASE $db");
}

$node->stop;
done_testing();
