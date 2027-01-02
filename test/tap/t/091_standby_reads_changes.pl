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

# A build on the primary replicates the note that its base holds every node
# change, and not the base.  The standby's own base is older, so the totals and
# labels in it must not be read as current.  Only nodes change here: a pending
# relationship closes some of the paths that read them.
$primary->safe_psql('postgres', q{
    SELECT count(pdb_create_node(i, 'Q', jsonb_build_object('u', i))) FROM generate_series(101, 110) i});
$primary->safe_psql('postgres', q{
    SELECT count(pdb_create_edge(i, i + 100, 'M', '{}')) FROM generate_series(1, 10) i});
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$primary->backup('built');
my $older = PostgreSQL::Test::Cluster->new('older');
$older->init_from_backup($primary, 'built', has_streaming => 1);
$older->start;
@queries = (
    (map { ["a count of $_", $cypher->("MATCH (n:$_) RETURN count(n) AS x")] } qw(P Q R)),
    ['the nodes of a label', $cypher->('MATCH (n:P) RETURN n.u AS u ORDER BY u')],
    ['a typed count', $cypher->('MATCH (a:P)-[:M]->(b:Q) RETURN count(*) AS x')],
    ['a count per node', $cypher->('MATCH (a:P) WHERE a.u < 5 RETURN a.u AS u, COUNT { (a)-->(:Q) } AS x ORDER BY u')],
    ['a count by a variable length',
     $cypher->('MATCH (a:P {u: 5})-[*1..3]->(b:Q) RETURN count(DISTINCT b) AS x')],
    ['a ranking', $cypher->('MATCH (a:P)-[:M]->(b:Q) RETURN a.u AS u, count(b) AS x ORDER BY x DESC, u LIMIT 3')],
);
my $compare = sub {
    my ($what) = @_;
    $primary->wait_for_replay_catchup($older);
    my $want = $answers->($on->($primary));
    is($answers->($on->($older)), $want, $what);
    return $want;
};
my $first = $compare->('a standby with the base of the newest build');
$primary->safe_psql('postgres', q{UPDATE pdb_nodes SET properties = '{"u": 20}' WHERE node_id = 20});
$compare->('a property changed');
# The base is still the newest, so its totals are read: a property is no reason
# to count the nodes one by one.
my $from_totals = sub { return (split /\n/, $_[0]->safe_psql('postgres',
    $cypher->('MATCH (n:P) RETURN count(n) AS x') . '; SELECT pdb_count_store_hits()'))[-1]; };
is($from_totals->($older), $from_totals->($primary), 'and the standby counts from the totals too');
isnt($from_totals->($older), '0', 'which the counter shows');
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$compare->('a build after a property changed');
$primary->safe_psql('postgres', $_) for (
    q{UPDATE pdb_nodes SET node_type = 'Q', node_labels = ARRAY['Q'] WHERE node_id IN (1, 2)},
    q{UPDATE pdb_nodes SET node_type = 'P', node_labels = ARRAY['P'] WHERE node_id IN (103, 105)},
    q{SELECT pdb_create_node(200, 'R', '{"u": 200}'), pdb_create_node(201, 'P', '{"u": 201}')},
    'DELETE FROM pdb_nodes WHERE node_id = 40');
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$last = $compare->('a build after nodes were relabelled, created and deleted');
isnt($last, $first, 'which changed the answers');
$older->promote;
is($answers->($on->($older)), $last, 'the same once it is promoted');
$older->restart;
is($answers->($on->($older)), $last, 'and after a restart');
$older->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($answers->($on->($older)), $last, 'and after a build of its own');
$older->stop;
$primary->stop;
done_testing();
