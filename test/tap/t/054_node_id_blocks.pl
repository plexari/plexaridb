# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 054_node_id_blocks.pl -- the node id sequence hands each session a block
# (CACHE 64), and every draw passes over an id a node holds.  A regress test
# runs in one session; the case is two:
#  - session A draws a block, commits ten nodes and keeps its connection, so
#    the rest of its block is cached;
#  - a re-sync moves the sequence back to the committed maximum, as the
#    imports' setval(MAX(node_id)) does, and session B's next block overlaps
#    A's cached ids; B commits nodes there;
#  - A creates again from its cached ids: the ones B's nodes hold are passed
#    over, every create is written, every id is one node's.
# Then the mapped graph's registration, its ids drawn in C, after
# explicit-id nodes that hold the ids just ahead of the sequence.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('node_id_blocks');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor is off, so no build runs behind the test;
# 021_janitor_follows_store.pl tests the janitor.
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

is($node->safe_psql('postgres',
        q{SELECT cache_size FROM pg_sequences WHERE sequencename = 'pdb_node_id_seq'}),
    '64', 'the node id sequence hands out blocks of 64');

my $create = q{SELECT count(*) FROM pdb_cypher('UNWIND range(1, %d) AS i CREATE (:%s {i: i})')};

# Session A: a block drawn, ten nodes committed, the rest of the block cached.
my $a = $node->background_psql('postgres');
$a->query_safe(sprintf($create, 10, 'W551B_A1'));
my $a_max = $node->safe_psql('postgres', 'SELECT max(node_id) FROM pdb_nodes');

# The re-sync back to the committed maximum, then session B's block: its ids
# are the ones A has cached.
$node->safe_psql('postgres', "SELECT setval('pdb_node_id_seq', $a_max)");
my $b = $node->background_psql('postgres');
$b->query_safe(sprintf($create, 20, 'W551B_B'));
my $b_min = $node->safe_psql('postgres',
    q{SELECT min(node_id) FROM pdb_nodes WHERE node_type = 'W551B_B'});
cmp_ok($b_min, '==', $a_max + 1, "B's block starts inside A's cached one");

# A again, from its cached ids: the twenty B holds are passed over.
$a->query_safe(sprintf($create, 60, 'W551B_A2'));
# and one at a time through pdb_next_node_id(), past the block's end
$a->query_safe(q{SELECT pdb_create_node(pdb_next_node_id(), 'W551B_A3') FROM generate_series(1, 70)});
$a->quit;
$b->quit;

is($node->safe_psql('postgres',
        q{SELECT count(*) FROM pdb_nodes WHERE node_type LIKE 'W551B_%'}),
    '160', 'every create written: 10 + 20 + 60 + 70 nodes');
is($node->safe_psql('postgres',
        q{SELECT count(*) - count(DISTINCT node_id) FROM pdb_nodes}),
    '0', 'every id one node\'s');
cmp_ok($node->safe_psql('postgres',
        q{SELECT min(node_id) FROM pdb_nodes WHERE node_type = 'W551B_A2'}),
    '>', $a_max + 20, "A's cached ids B holds were passed over");

# The mapped graph's registration after explicit-id nodes that hold the
# next ids the sequence would give.
my $next = $node->safe_psql('postgres',
    q{SELECT last_value + 1 FROM pdb_node_id_seq});
$node->safe_psql('postgres', qq{
    SELECT pdb_create_node(g, 'W551B_X') FROM generate_series($next, $next + 99) g;
    CREATE TABLE public.w551b_src (id int PRIMARY KEY, name text);
    INSERT INTO public.w551b_src SELECT i, 'n' || i FROM generate_series(1, 40) i;
});
my ($ret, $out, $err) = $node->psql('postgres',
    q{SELECT pdb_mapped_graph_create('w551b_g', 'public.w551b_src', ARRAY['id']) IS NOT NULL});
is($ret, 0, 'the registration after explicit ids ahead of the sequence succeeds')
  or diag($err);
is($node->safe_psql('postgres',
        q{SELECT count(*) FROM pdb_nodes n JOIN pdb_mapped_node_map m USING (node_id)
           WHERE m.source_table = 'w551b_src'}),
    '40', 'the registration wrote a node a row');
is($node->safe_psql('postgres',
        q{SELECT count(*) - count(DISTINCT node_id) FROM pdb_nodes}),
    '0', 'every id still one node\'s');

$node->stop;
done_testing();
