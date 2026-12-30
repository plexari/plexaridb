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
# keeps a higher one (one role's registrations wait for each other), and a
# graph store built then has a number below its highest that no type holds.
# The next new type takes it.  The store cannot name that type until its next
# build, and must not answer for it before.
#
# A build in the transaction that registers a type puts the type's name in the
# base, which stays when the transaction rolls back.  No other type then gets
# that number until a build drops the name, and the same type gets it back.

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
$node->safe_psql('postgres', 'CREATE ROLE third SUPERUSER');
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

# A build inside the transaction that registers a type.  %query asks for
# LIKES; here the same shapes ask for the type each case ends with.
sub names
{
    return $node->safe_psql('postgres',
        q{SELECT string_agg(edge_type, ',' ORDER BY edge_type) FROM pdb_store_edge_type_counts()});
}
sub same_after_build
{
    my ($type, $case) = @_;
    s/LIKES/$type/g foreach values %query;
    my %before = answers();
    $node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
    my %after = answers();
    foreach my $k (sort keys %query)
    {
        like($after{$k}, qr/^\{/, "$case, $k: there is an answer");
        is($before{$k}, $after{$k}, "$case, $k: the same before the build as after it");
    }
    s/$type/LIKES/g foreach values %query;
}
my $edges = q{SELECT pdb_create_edge(1, 5, '%1$s', '{}'); SELECT pdb_create_edge(5, 6, '%1$s', '{}');};
my $number = q{SELECT type_id FROM pdb_edge_types WHERE edge_type = '%s'};

sub register_build_roll_back
{
    my ($type) = @_;
    my $out = $node->safe_psql('postgres', 'BEGIN; ' . sprintf($edges, $type) .
        'SELECT pdb_graph_store_build();' . sprintf($number, $type) . '; ROLLBACK');
    $out =~ s/.*\n//s;
    return $out;
}

my $undone = register_build_roll_back('UNDONE');
like(names(), qr/\bUNDONE\b/, 'a build that rolled back leaves its type name in the store');
$node->safe_psql('postgres', sprintf($edges, 'NEXT'));
isnt($node->safe_psql('postgres', sprintf($number, 'NEXT')), $undone,
    'another new type does not take its number');
same_after_build('NEXT', 'another type');
unlike(names(), qr/\bUNDONE\b/, 'the next build drops the name');

my $again = register_build_roll_back('AGAIN');
$node->safe_psql('postgres', sprintf($edges, 'BETWEEN'));
$node->safe_psql('postgres', sprintf($edges, 'AGAIN'));
is($node->safe_psql('postgres', sprintf($number, 'AGAIN')), $again,
    'the same type gets the number the store has it under');
same_after_build('AGAIN', 'the same type');

# Two sessions register one name; the first also builds, and rolls back while
# the second waits for the name.  A third role's new type waits for neither.
my $first = $node->background_psql('postgres');
$first->query_safe('SET ROLE other');
$first->query_safe('BEGIN');
$first->query_safe(sprintf($edges, 'TWICE'));
my $first_number = $first->query_safe(sprintf($number, 'TWICE'));
my $second = $node->background_psql('postgres');
$second->query_until(qr/started/, "\\echo started\n" . sprintf($edges, 'TWICE') . "\n");
$node->poll_query_until('postgres', q{
    SELECT EXISTS (SELECT 1 FROM pg_locks WHERE NOT granted)})
    or die 'the second session never waited';
$node->safe_psql('postgres', 'SET ROLE third; ' . sprintf($edges, 'MEANWHILE'));
$first->query_safe('SELECT pdb_graph_store_build()');
$first->query_safe('ROLLBACK');
$first->quit;
$second->quit;
is($node->safe_psql('postgres', sprintf($number, 'TWICE')), $first_number,
    'a session that waited for the name gets the number the store has it under');
same_after_build('TWICE', 'two sessions');

# Long names that share the bytes the store keeps are one name to it.  Their
# registrations wait for each other on a lock PostgreSQL sees, so a timeout
# or the deadlock detector can end the wait.
my $long = 'L' x 63;
$node->safe_psql('postgres', sprintf($edges, "${long}_A") . 'SELECT pdb_graph_store_build()');
my $holder = $node->background_psql('postgres');
$holder->query_safe('SET ROLE other');
$holder->query_safe('BEGIN');
$holder->query_safe(sprintf($edges, "${long}_B"));
my ($ret, $out, $err) = $node->psql('postgres',
    "SET lock_timeout = '500ms'; SET statement_timeout = '20s'; SET ROLE third; " .
    sprintf($edges, "${long}_C"));
like($err, qr/due to lock timeout/, 'a long name waits for its like on a lock');
$holder->query_safe('COMMIT');
$holder->quit;
$node->safe_psql('postgres', 'SET ROLE third; ' . sprintf($edges, "${long}_C"));
is($node->safe_psql('postgres',
        "SELECT count(DISTINCT type_id) FROM pdb_edge_types WHERE edge_type LIKE '${long}%'"),
    '3', 'and each gets a number of its own');

# A transaction that commits after its build: the store knows the new type at
# once, for the SQL walks as well, which refuse a type it cannot name.
$node->safe_psql('postgres', 'BEGIN; ' . sprintf($edges, 'KEPT') .
    'SELECT pdb_graph_store_build(); COMMIT');
is($node->safe_psql('postgres', q{SELECT count(*) FROM pdb_friends_within(1, 2, 'KEPT')}), '2',
    'a walk by the new type answers right after the commit');
same_after_build('KEPT', 'committed');

$node->stop;
done_testing();
