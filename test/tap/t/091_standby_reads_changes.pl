# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A standby's sessions, and the server it becomes when promoted, read every
# change the primary committed since the graph store was last built.
#
# Redo appends those changes to the standby's journal and not to the shared
# buffer, which its first read filled.  A path that takes an empty buffer
# for "nothing pending" answers from the base alone, without the changes;
# and a promoted server reads the buffer, which must be filled again first.
# Each query is asked on both servers and must answer alike.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1);
$primary->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$primary->append_conf('postgresql.conf', 'plexaridb.csr_janitor_enabled = off');
$primary->start;
$primary->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$primary->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public, pg_catalog');
$primary->safe_psql('postgres', q{
    SELECT count(pdb_create_node(i, 'P', jsonb_build_object('u', i))) FROM generate_series(1, 40) i});
$primary->safe_psql('postgres', q{
    SELECT count(pdb_create_edge(i, i + 1, 'K', '{}')) FROM generate_series(1, 20) i});
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$primary->backup('bkp');

my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'bkp', has_streaming => 1);
$standby->start;

my $cypher = sub { my ($q) = @_;
    return "SELECT string_agg(j::text, ' ') FROM pdb_cypher(\$c\$$q\$c\$) j"; };
my @queries = (
    ['relationships in SQL', 'SELECT count(*) FROM pdb_edges'],
    ['rows of a hop', $cypher->('MATCH (a:P {u: 1})-[:K]->(b) RETURN b.u AS x ORDER BY x')],
    ['a typed count', $cypher->('MATCH ()-[r:K]->() RETURN count(r) AS x')],
    ['two hops', $cypher->('MATCH (a:P {u: 1})-[:K]->()-[:K]->(c) RETURN count(*) AS x')],
    ['a variable length', $cypher->('MATCH (a:P {u: 1})-[:K*1..3]->(b) RETURN count(DISTINCT b) AS x')],
    ['a grouped count', $cypher->('MATCH (a:P)-[:K]->(b:P) RETURN a.u AS u, count(b) AS x ORDER BY x DESC, u LIMIT 2')],
    ['a label count', $cypher->('MATCH (n:P) RETURN count(n) AS x')],
    ['a walk', 'SELECT pdb_graph_store_bfs(1, 1)'],
    ["a node's run", 'SELECT pdb_graph_store_segment_peek(1)'],
);
my $answers = sub {
    my ($ask) = @_;
    return join("\n", map { "$_->[0]: " . $ask->($_->[1]) } @queries);
};
my $on = sub { my ($node) = @_; return sub { return $node->safe_psql('postgres', $_[0]); }; };

# A session that stays, so what it keeps from one read to the next counts.
my $kept = $standby->background_psql('postgres', on_error_stop => 0);
my $in_kept = sub { return scalar $kept->query($_[0]); };

$primary->wait_for_replay_catchup($standby);
is($answers->($in_kept), $answers->($on->($primary)), 'the standby reads the base it was given');

my $step = sub {
    my ($what, $sql) = @_;
    $primary->safe_psql('postgres', $sql);
    $primary->wait_for_replay_catchup($standby);
    my $want = $answers->($on->($primary));
    is($answers->($in_kept), $want, "$what: a session that read before");
    is($answers->($on->($standby)), $want, "$what: a new session");
    return $want;
};
$step->('relationships and a node created', q{
    SELECT pdb_create_edge(1, 30, 'K', '{}'), pdb_create_edge(1, 31, 'K', '{}'),
           pdb_create_node(77, 'P', '{"u": 77}')});
$step->('one more relationship', q{SELECT pdb_create_edge(1, 33, 'K', '{}')});
my $last = $step->('a relationship deleted',
    'DELETE FROM pdb_edges WHERE from_node = 1 AND to_node = 30');

$standby->promote;
is($answers->($in_kept), $last, 'promoted: the session that stayed reads every replicated change');
is($answers->($on->($standby)), $last, 'promoted: and so does a new one');

my $before = $standby->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges');
$standby->safe_psql('postgres', q{SELECT pdb_create_edge(1, 36, 'K', '{}')});
is($standby->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges'), $before + 1,
   'a write on the promoted server adds to them');
my $written = $answers->($on->($standby));
$standby->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($answers->($on->($standby)), $written, 'and a build there keeps every one');
$kept->quit;
$standby->stop;
$primary->stop;
done_testing();
