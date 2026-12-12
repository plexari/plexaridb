# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 040_store_held_past_buffer.pl -- a build that leaves more out of its base
# than the delta buffer holds.
#
# A build folds into its base only the changes every open snapshot sees,
# and refills the buffer from the journal past the base's position.  When
# an old snapshot keeps more changes out than the buffer's capacity, the
# buffer holds the first of them and the journal holds them all: the
# buffer must say so (stale), or a reader takes it for the whole delta and
# the changes past its capacity are missing from every read until the next
# write overflows it again.
#
# The count before the build is the count after it, for a new session and
# for the one that holds the snapshot; and the build that follows the
# snapshot's end takes everything in.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('heldpast');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
plexaridb.delta_capacity = 10000
});
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');

sub trim { my $s = shift; $s =~ s/^\s+|\s+$//g; return $s; }

$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapHeld', ARRAY['TapHeld'] FROM generate_series(9400001, 9400006) i;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (940000001, 9400001, 9400002, 'TAP_HELD');
});
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

# By the table, by the topology alone, and by one node's own relationships.
my $count_sql = q{
    SELECT (SELECT count(*) FROM pdb_edges WHERE from_node BETWEEN 9400001 AND 9400006)
        || '|' ||
           (SELECT count(*) FROM pdb_edges_topology WHERE to_node BETWEEN 9400001 AND 9400006)
        || '|' ||
           (SELECT count(*) FROM pdb_edges WHERE from_node = 9400003)};
my $info_sql = 'SELECT pdb_graph_store_info()';

my $holder = $node->background_psql('postgres');
$holder->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
is(trim($holder->query_safe($count_sql)), '1|1|0', 'the snapshot: one relationship');

# Two buffer entries a relationship: 14,000 against a capacity of 10,000.
$node->safe_psql('postgres', q{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 940010000 + g, 9400001 + (g % 6), 9400001 + ((g + 1) % 6), 'TAP_HELD'
      FROM generate_series(1, 7000) g;
});
is($node->safe_psql('postgres', $count_sql), '7001|7001|1167', 'before the build: every relationship');

my @held = split /\n/, $node->safe_psql('postgres', q{
    SELECT pdb_graph_store_build() IS NOT NULL;
    SELECT (regexp_match(pdb_graph_store_info(), 'build_fold_held=(\d+)'))[1];
});
is($held[-1], '14000', 'the build leaves the writes after the snapshot out of its base');
like($node->safe_psql('postgres', $info_sql), qr/stale=YES, dropped=4000/,
     'the buffer says what it could not hold');
# A tail that cannot fit is not read into the buffer: every commit would
# wait on the slot's lock for a refill that ends stale.
like($node->safe_psql('postgres', $info_sql), qr/delta_pending=0, /,
     'and holds none of a tail it cannot hold whole');
is($node->safe_psql('postgres', $count_sql), '7001|7001|1167',
   'after the build: a new session reads every relationship');
is(trim($holder->query_safe($count_sql)), '1|1|0', 'and the snapshot reads its one');
$holder->query_safe('COMMIT');
$holder->quit;

@held = split /\n/, $node->safe_psql('postgres', q{
    SELECT pdb_graph_store_build() IS NOT NULL;
    SELECT (regexp_match(pdb_graph_store_info(), 'build_fold_held=(\d+)'))[1];
});
is($held[-1], '0', 'a build after the snapshot ends holds nothing back');
like($node->safe_psql('postgres', $info_sql), qr/stale=no, dropped=0/, 'and the buffer is whole');
is($node->safe_psql('postgres', $count_sql), '7001|7001|1167', 'with every relationship in the base');

$node->stop;
done_testing();
