# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A database with the extension and nothing else -- what the README's
# install steps leave a user, and what no regress database is (the
# template loads the runtime modules).  The friends fast path
# (plexaridb.varexpand_csr_friends, on by default) serves an undirected
# one-type variable-length hop with a destination filter through
# pdb_friends_within(), which CREATE EXTENSION must define.  The walk
# answers the destination SET; each shape is run with the switch on and
# off, and both must give the per-trail answer: a read that keeps
# repeats is served per path, and a set read gets the anchor back when a
# closed trail (here a reciprocal pair) reaches it.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('extonly');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor (the background worker that builds the store after writes)
# has a TAP test of its own: a build of its own beside this test's explicit
# builds would skip them with a NOTICE (check-tap-janitor.sh holds every
# store-building TAP test to this).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

is($node->safe_psql('postgres',
       q{SELECT to_regprocedure('plexaridb.pdb_friends_within(bigint, integer, text)') IS NOT NULL}),
   't', 'CREATE EXTENSION defines the function the friends fast path calls');

# Persons 1..8 (age 20 + 5 * id); a 1-2-3-4-1 cycle with a reciprocal
# 2->1 beside 1->2, a tail 4-5-6 and an island 7-8, all V23KNOWS.
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 923000 + g, 'V23Person', ARRAY['V23Person'],
           jsonb_build_object('id', g, 'age', 20 + 5 * g)
    FROM generate_series(1, 8) g;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
      (924001, 923001, 923002, 'V23KNOWS'),
      (924002, 923003, 923002, 'V23KNOWS'),
      (924003, 923003, 923004, 'V23KNOWS'),
      (924004, 923001, 923004, 'V23KNOWS'),
      (924005, 923004, 923005, 'V23KNOWS'),
      (924006, 923006, 923005, 'V23KNOWS'),
      (924007, 923007, 923008, 'V23KNOWS'),
      (924008, 923002, 923001, 'V23KNOWS');
    SELECT pdb_graph_store_build();
});

# The rows of a statement, one line each, in a fresh session with the
# given settings.
my $rows = sub {
    my ($set, $cypher) = @_;
    return $node->safe_psql('postgres',
        "$set SELECT r::text FROM pdb_cypher(\$q\$$cypher\$q\$) r");
};

# The trails from person 1 within two hops, to a person younger than 40
# (ids 1, 2, 3): 1-2 twice (the pair), 1-2-1 twice (the pair both ways
# round: the anchor), 1-2-3 twice, 1-4-3.
my @shapes = (
    [ 'per-trail rows',
      q{MATCH (a:V23Person {id: 1})-[:V23KNOWS*1..2]-(b:V23Person) WHERE b.age < 40 RETURN b.id AS id ORDER BY id},
      join("\n", map { qq({"id": $_}) } (1, 1, 2, 2, 3, 3, 3)) ],
    [ 'DISTINCT, anchor over the reciprocal pair',
      q{MATCH (a:V23Person {id: 1})-[:V23KNOWS*1..2]-(b:V23Person) WHERE b.age < 40 RETURN DISTINCT b.id AS id ORDER BY id},
      join("\n", map { qq({"id": $_}) } (1, 2, 3)) ],
    [ 'count(DISTINCT)',
      q{MATCH (a:V23Person {id: 1})-[:V23KNOWS*1..2]-(b:V23Person) WHERE b.age < 40 RETURN count(DISTINCT b) AS n},
      '{"n": 3}' ],
    [ 'one hop: the pair is no closed trail of length 1',
      q{MATCH (a:V23Person {id: 1})-[:V23KNOWS*1]-(b:V23Person) WHERE b.age < 40 RETURN DISTINCT b.id AS id ORDER BY id},
      '{"id": 2}' ],
);

for my $s (@shapes) {
    my ($name, $cypher, $want) = @$s;
    is($rows->('SET plexaridb.log_expand_sql = on;', $cypher), $want,
       "$name: the defaults");
    is($rows->('SET plexaridb.varexpand_csr_friends = off;', $cypher), $want,
       "$name: the switch off");
}

# The walk served the set reads, with the anchor where a closed trail
# admits it, and declined the per-trail read (the only depth-2 shape
# without DISTINCT), leaving it to the plans after it.  The count(DISTINCT)
# is answered by another fast path, which counts the walk's frontier and
# reads each destination's age from the store, so the friends walk serves
# only the DISTINCT rows at depth 2.
my $log = slurp_file($node->logfile);
like($log, qr/pdb_friends_within\(923001, 2, 'V23KNOWS'\) UNION ALL SELECT 923001::bigint/,
     'the friends walk served a set read, the anchor added');
like($log, qr/pdb_friends_within\(923001, 1, 'V23KNOWS'\)\)/,
     'the one-hop set read was served without the anchor');
like($log, qr/pdb_expand_sql\[native_frontier\/record_filter\]/,
     'the count(DISTINCT) was the frontier count, its filter read per node');
my $served = () = $log =~ /pdb_friends_within\(923001, 2,/g;
is($served, 1, 'the walk served the depth-2 DISTINCT read, not the per-trail read');

$node->stop;
done_testing();
