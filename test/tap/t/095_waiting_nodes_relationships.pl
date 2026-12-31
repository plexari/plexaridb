# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A relationship of a node that waits in pdb_nodes_staging waits with it.
#
# A bulk load writes its nodes to pdb_nodes_staging, and the next build takes
# them in.  Some builds leave them there: one beside an older snapshot, one
# in a read-only session, and one on a standby.  A build writes a
# relationship beside its two nodes, so a build that took in a relationship
# whose node it left waiting would drop it, and the build that later takes
# the node in would not have it.  Here each such build runs over staged
# nodes with relationships between them, and every relationship is there
# once a build has taken the nodes in, also after a crash in between.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1);
$primary->append_conf('postgresql.conf',
    "shared_preload_libraries = 'plexaridb'\nplexaridb.csr_janitor_enabled = off\n");
$primary->start;

my $build = 'SELECT pdb_graph_store_build()';
my $nodes = q{INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels)
              SELECT g, 'P', ARRAY['P'] FROM generate_series(50, 53) g};
# The bulk loaders write relationships past the foreign keys.  One joins a
# node the store holds, and a node written after them waits behind them.
my $relationships = q{SET session_replication_role = replica;
    INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
    SELECT 900 + g, 49 + g, 50 + g, pdb_edge_type_id('K') FROM generate_series(1, 3) g;
    INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
    VALUES (910, 1, 50, pdb_edge_type_id('K'));
    RESET session_replication_role;
    SELECT pdb_create_node(2, 'P', '{}')};
my $all = '901,902,903,910|4|6';

sub db {
    my ($name) = @_;
    $primary->safe_psql('postgres', "CREATE DATABASE $name");
    $primary->safe_psql($name, 'CREATE EXTENSION plexaridb');
    $primary->safe_psql('postgres',
        "ALTER DATABASE $name SET search_path = plexaridb, public, pg_catalog");
    $primary->safe_psql($name, q{SELECT pdb_create_node(1, 'P', '{}')});
    $primary->safe_psql($name, $build);
}

# The relationships' ids, how many Cypher finds, and the number of nodes.
sub graph {
    my ($node, $name) = @_;
    return $node->safe_psql($name, q{
        SELECT (SELECT string_agg(edge_id::text, ',' ORDER BY edge_id) FROM pdb_edges),
               (SELECT count(*) FROM pdb_cypher('MATCH (a)-[r:K]->(b) RETURN id(a) AS a')),
               (SELECT count(*) FROM pdb_nodes)});
}

# 1. An older snapshot, taken after the relationships and before their nodes.
db('snap');
$primary->safe_psql('snap', $relationships);
my $old = $primary->background_psql('snap');
$old->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$old->query_safe('SELECT count(*) FROM pg_class');
$primary->safe_psql('snap', $nodes);
$primary->safe_psql('snap', $build);
is($primary->safe_psql('snap', 'SELECT count(*) FROM pdb_nodes_staging'), '4',
    'snapshot: the nodes wait');
$primary->safe_psql('snap', $build);
$old->query_safe('COMMIT');
$old->quit;
$primary->safe_psql('snap', $build);
is(graph($primary, 'snap'), $all, 'snapshot: the next build has the nodes and their relationships');

# 2. A read-only session's build.
db('ro');
$primary->safe_psql('ro', $nodes);
$primary->safe_psql('ro', $relationships);
$primary->safe_psql('ro', "SET default_transaction_read_only = on; $build");
is($primary->safe_psql('ro', 'SELECT count(*) FROM pdb_nodes_staging'), '4', 'read-only: the nodes wait');
$primary->safe_psql('ro', $build);
is(graph($primary, 'ro'), $all, 'read-only: the next build has the nodes and their relationships');

# 3. The same, with a relationship deleted and a crash before the next build.
db('crash');
$primary->safe_psql('crash', $nodes);
$primary->safe_psql('crash', $relationships);
$primary->safe_psql('crash', "SET default_transaction_read_only = on; $build");
$primary->safe_psql('crash', 'DELETE FROM pdb_edges WHERE edge_id = 902');
$primary->stop('immediate');
$primary->start;
$primary->safe_psql('crash', $build);
is(graph($primary, 'crash'), '901,903,910|3|6', 'crash: the changes that waited are there, in order');

# 4. A standby's build, then its promotion and next build; then the primary's own.
db('sb');
$primary->backup('base');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'base', has_streaming => 1);
$standby->start;
$primary->safe_psql('sb', $nodes);
$primary->safe_psql('sb', $relationships);
$primary->wait_for_catchup($standby);
$standby->safe_psql('sb', $build);
$primary->wait_for_catchup($standby);
$standby->promote;
$standby->safe_psql('sb', $build);
is(graph($standby, 'sb'), $all, 'standby: promoted, its next build has the nodes and their relationships');
$primary->safe_psql('sb', $build);
is(graph($primary, 'sb'), $all, 'primary: its build has them too');

# 5. The pdb_edges view writes a relationship's properties before it, and an
#    update of its type deletes the old row first.  Those changes wait with
#    it: taken in without it, they would leave it without its properties.
#    A staged row replaces node 50, so relationships of 50 wait as well.
db('props');
$primary->safe_psql('props', q{
    SELECT pdb_create_node(50, 'P', '{}');
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, weight)
    VALUES (920, 1, 50, 'OLD', '{"k": 920}', 9)});
$primary->safe_psql('props', $build);
$primary->safe_psql('props', $nodes);
$primary->safe_psql('props', q{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties, weight)
    VALUES (921, 1, 50, 'K', '{"k": 921}', 1), (922, 50, 1, 'K', '{"k": 922}', 2)});
$primary->safe_psql('props', q{UPDATE pdb_edges SET edge_type = 'NEW' WHERE edge_id = 920});
$primary->safe_psql('props', q{SET session_replication_role = replica;
    INSERT INTO pdb_edges_topology (edge_id, from_node, to_node, edge_type_id)
    VALUES (923, 51, 52, pdb_edge_type_id('K'));
    INSERT INTO pdb_edge_payload (edge_id, properties, weight) VALUES (923, '{"k": 923}', 3)});
my $props = q{SELECT string_agg(edge_id || ':' || edge_type || ':' || coalesce(properties ->> 'k', '-')
                                || ':' || coalesce(weight::text, '-'), ' ' ORDER BY edge_id) FROM pdb_edges};
my $every = '920:NEW:920:9 921:K:921:1 922:K:922:2 923:K:923:3';
is($primary->safe_psql('props', $props), $every, 'properties: as written');
$primary->safe_psql('props', "SET default_transaction_read_only = on; $build");
is($primary->safe_psql('props', $props), $every, 'properties: as written after the build that leaves the nodes');
$primary->safe_psql('props', $build);
is($primary->safe_psql('props', $props), $every, 'properties: and after the build that takes them in');

$standby->stop;
$primary->stop;
done_testing();
