# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# Cypher finds the relationships of a new type that took a freed type number.
#
# A relationship type gets the lowest free number.  A registration that
# rolls back frees its number while a type another role registered beside it
# keeps a higher one (one role's registrations wait for each other), and a graph store built then has a number below its highest
# that no type holds.  The next new type takes it.  The store cannot name
# that type until its next build, and must not answer for it before.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('freed_type_number');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', 'plexaridb.csr_janitor_enabled = off');
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public, pg_catalog');
$node->safe_psql('postgres', q{
    SELECT count(pdb_create_node(i, 'P', '{}')) FROM generate_series(1, 6) i;
    SELECT pdb_create_edge(1, 2, 'FIRST', '{}')});

$node->safe_psql('postgres', 'CREATE ROLE other SUPERUSER');
my $rolled = $node->background_psql('postgres');
$rolled->query_safe('SET ROLE other');
$rolled->query_safe('BEGIN');
$rolled->query_safe(q{SELECT pdb_create_edge(2, 3, 'ROLLED_BACK', '{}')});
$node->safe_psql('postgres', q{SELECT pdb_create_edge(3, 4, 'BESIDE', '{}')});
$rolled->query_safe('ROLLBACK');
$rolled->quit;
is($node->safe_psql('postgres',
        q{SELECT string_agg(edge_type || '=' || type_id, ',' ORDER BY type_id) FROM pdb_edge_types}),
    'FIRST=0,BESIDE=2', 'the rolled-back type freed a number below the highest');

$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$node->safe_psql('postgres', q{SELECT pdb_create_edge(1, 5, 'LIKES', '{}');
    SELECT pdb_create_edge(5, 6, 'LIKES', '{}')});
is($node->safe_psql('postgres', q{SELECT type_id FROM pdb_edge_types WHERE edge_type = 'LIKES'}),
    '1', 'a new type takes it');

# Each shape, and the answer the same graph gives after a build.
my %query = (
    'a typed hop' => 'MATCH (a)-[r:LIKES]->(b) RETURN id(a) AS a, id(b) AS b',
    'an untyped hop' => 'MATCH (a)-[r]->(b) RETURN id(a) AS a, type(r) AS t, id(b) AS b',
    'an undirected hop' => 'MATCH (a)-[r:LIKES]-(b) RETURN id(a) AS a, id(b) AS b',
    'a typed count' => 'MATCH ()-[r:LIKES]->() RETURN count(r) AS n',
    'a count by type' => 'MATCH ()-[r]->() RETURN type(r) AS t, count(*) AS n',
    'a count by node' => 'MATCH (a)-[:LIKES]->(b) RETURN id(a) AS a, count(b) AS n',
    'two hops' => 'MATCH (a)-[:LIKES]->(b)-[:LIKES]->(c) RETURN id(a) AS a, id(c) AS c',
    'a variable length' => 'MATCH (a)-[:LIKES*1..2]->(b) RETURN id(a) AS a, id(b) AS b',
    'a pattern in WHERE' => 'MATCH (a:P) WHERE (a)-[:LIKES]->() RETURN id(a) AS a',
    'two types' => 'MATCH (a)-[r:LIKES|FIRST]->(b) RETURN type(r) AS t, id(b) AS b');

sub answers
{
    my %out;
    foreach my $k (sort keys %query)
    {
        my ($ret, $rows, $err) = $node->psql('postgres',
            "SELECT string_agg(r::text, ' ' ORDER BY r::text) FROM pdb_cypher(\$c\$$query{$k}\$c\$) r");
        $out{$k} = $err eq '' ? $rows : "failed: $err";
    }
    return %out;
}

my %pending = answers();
$node->append_conf('postgresql.conf', 'plexaridb.segmented_store = on');
$node->restart;
cmp_ok($node->safe_psql('postgres', 'SELECT pdb_graph_store_minor_fold()'), '>', 0,
    'the changes go into a fold segment');
my %folded = answers();
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my %built = answers();
foreach my $k (sort keys %query)
{
    like($built{$k}, qr/^\{/, "$k: there is an answer");
    is($pending{$k}, $built{$k}, "$k: the same before the build as after it");
    is($folded{$k}, $built{$k}, "$k: and once the changes are folded");
}
$node->stop;
done_testing();
