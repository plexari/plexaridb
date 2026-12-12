# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 041_delta_index_carried.pl -- a backend's index of the journal, carried
# onto a newer base.
#
# Past the delta buffer the journal is the delta, and a backend indexes it
# once and extends the index by what is committed after.  A build folds
# into its base only the changes every open snapshot sees, so when it
# publishes, the journal past the new base's position is mostly what the
# backend's index already holds.  The backend keeps those entries, in the
# orders it had them, and reads from the journal only the part its index
# cannot give back; it does not build again.
#
# A session that reads through such an index must answer as a session
# that has none and builds from the journal -- that comparison is the
# test, beside the count of relationships the writes left, with the build
# counter showing which way the reader took:
#
#   1. the new base's position is a tail the index remembers: everything
#      past it is kept, nothing is read again;
#   2. the position falls between two remembered tails: the journal up to
#      the later one is read, the rest kept, and the two are merged;
#   3. a writer the index took in while it ran, rolled back by the time
#      of the publish.
#
# The writes add and delete relationships (a delete in the kept part of
# one whose insert the base took in, so the direction of each entry counts
# from a different start), change relationship and node properties, and
# add relationships from a node the base does not hold.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('carried');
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

# Every relationship that touches the fixture's nodes, from both ends, with
# its properties; and the nodes' own.
my $answer_sql = q{
    SELECT (SELECT count(*) || ':' || coalesce(md5(string_agg(
                edge_id || '>' || to_node || coalesce(properties::text, ''), ','
                ORDER BY edge_id)), '-')
              FROM pdb_edges WHERE from_node BETWEEN 9401001 AND 9401099)
        || '|' ||
           (SELECT count(*) || ':' || coalesce(sum(edge_id), 0)
              FROM pdb_edges_topology WHERE to_node BETWEEN 9401001 AND 9401099)
        || '|' ||
           (SELECT string_agg(e.c::text, ',' ORDER BY n)
              FROM generate_series(9401001, 9401006) n,
                   LATERAL (SELECT count(*) c FROM pdb_edges WHERE from_node = n) e)
        || '|' ||
           (SELECT count(*) || ':' || coalesce(md5(string_agg(
                node_id || coalesce(properties::text, ''), ',' ORDER BY node_id)), '-')
              FROM pdb_nodes WHERE node_id BETWEEN 9401001 AND 9401099)};
my $builds_sql = 'SELECT pdb_delta_index_builds()';

$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT i, 'TapCarry', ARRAY['TapCarry'], jsonb_build_object('v', 0)
      FROM generate_series(9401001, 9401006) i;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
    SELECT 940100000 + g, 9401001 + (g % 3), 9401004 + (g % 3), 'TAP_CARRY',
           jsonb_build_object('w', g)
      FROM generate_series(1, 12) g;
});
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

# Past the buffer: two entries a relationship.
my $next_fill = 940200000;
my $expect = 12;        # the relationships the writes so far left
sub fill
{
    my ($n) = @_;
    $expect += $n;
    $node->safe_psql('postgres', qq{
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        SELECT $next_fill + g, 9401001 + (g % 6), 9401001 + ((g + 1) % 6), 'TAP_CARRY_FILL'
          FROM generate_series(1, $n) g;
    });
    $next_fill += $n;
}
# A little of everything, numbered so each round's rows are its own.
sub mixed
{
    my ($k) = @_;
    my $base = 940300000 + $k * 1000;
    my $new_node = 9401010 + $k;
    my $fill_victim = 940200000 + $k * 7 + 1;
    $expect += 11 - 3;
    $node->safe_psql('postgres', qq{
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties)
        SELECT $base + g, 9401001 + (g % 6), 9401001 + ((g + 2) % 6), 'TAP_CARRY',
               jsonb_build_object('w', g, 'round', $k)
          FROM generate_series(1, 9) g;
    });
    $node->safe_psql('postgres', "DELETE FROM pdb_edges WHERE edge_id = $base + 4");
    $node->safe_psql('postgres', "DELETE FROM pdb_edges WHERE edge_id = $fill_victim");
    $node->safe_psql('postgres', "DELETE FROM pdb_edges WHERE edge_id = 940100000 + $k");
    $node->safe_psql('postgres', qq{
        UPDATE pdb_edges SET properties = jsonb_build_object('w', -$k) WHERE edge_id = $base + 5});
    $node->safe_psql('postgres', qq{
        UPDATE pdb_edges SET properties = jsonb_build_object('w', -$k) WHERE edge_id = 940100012 - $k});
    $node->safe_psql('postgres', qq{
        UPDATE pdb_nodes SET properties = jsonb_build_object('v', $k) WHERE node_id = 9401001 + $k});
    $node->safe_psql('postgres', qq{
        INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
        VALUES ($new_node, 'TapCarry', ARRAY['TapCarry'], jsonb_build_object('v', $k));
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        VALUES ($base + 500, $new_node, 9401001, 'TAP_CARRY'),
               ($base + 501, 9401002, $new_node, 'TAP_CARRY');
    });
}
# A snapshot older than what follows: the next build leaves that out of
# its base.
sub holder
{
    my $h = $node->background_psql('postgres');
    $h->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
    $h->query_safe('SELECT count(*) FROM pdb_nodes');
    return $h;
}
sub release { my $h = shift; $h->query_safe('COMMIT'); $h->quit; }
# The build's own session reports what it held back.
sub build_held
{
    my @l = split /\n/, $node->safe_psql('postgres', q{
        SELECT pdb_graph_store_build() IS NOT NULL;
        SELECT (regexp_match(pdb_graph_store_info(), 'build_fold_held=(\d+)'))[1];
    });
    return $l[-1];
}

fill(5100);
like($node->safe_psql('postgres', 'SELECT pdb_graph_store_info()'),
     qr/dropped=[1-9]/, 'fixture: the delta buffer overflowed');

my $reader = $node->background_psql('postgres');
my $fresh = sub { return $node->safe_psql('postgres', $answer_sql); };
# The reader's answer, once it counts what the writes left.
my $read = sub {
    my $a = trim($reader->query_safe($answer_sql));
    return $a =~ /^$expect:/ ? $a : "the reader counts wrong: $a (expected $expect)";
};
my $builds = sub { return trim($reader->query_safe($builds_sql)); };

is($read->(), $fresh->(), 'the reader indexes the journal');
my $b0 = $builds->();
cmp_ok($b0, '>=', 1, 'and built its index for it');

# ---------------------------------------------------------------------------
# 1. The new base ends where the index remembers a tail.
# ---------------------------------------------------------------------------
my $h = holder();
mixed(1);
fill(6000);
is($read->(), $fresh->(), 'remembered tail: the reader extends over the writes');
is($builds->(), $b0, 'remembered tail: without building');
cmp_ok(build_held(), '>', 10000, 'remembered tail: the build leaves the writes after the snapshot out');
like($node->safe_psql('postgres', 'SELECT pdb_graph_store_info()'),
     qr/dropped=[1-9]/, 'remembered tail: what it left out is past the buffer');
is($read->(), $fresh->(), 'remembered tail: on the new base the reader answers as a fresh build does');
is($builds->(), $b0, 'remembered tail: and kept its index');
release($h);

# ---------------------------------------------------------------------------
# 2. The new base ends between two tails the index remembers: a write the
#    reader does not read past before the snapshot, then two it does.
# ---------------------------------------------------------------------------
mixed(2);
$h = holder();
mixed(3);
fill(2100);
is($read->(), $fresh->(), 'between tails: the reader extends over the first writes');
mixed(4);
fill(6000);
is($read->(), $fresh->(), 'between tails: and over the second');
is($builds->(), $b0, 'between tails: without building');
cmp_ok(build_held(), '>', 10000, 'between tails: the build leaves the writes after the snapshot out');
is($read->(), $fresh->(), 'between tails: on the new base the reader answers as a fresh build does');
is($builds->(), $b0, 'between tails: and kept its index');
mixed(5);
is($read->(), $fresh->(), 'between tails: the carried index extends');
is($builds->(), $b0, 'between tails: in place');
release($h);

# ---------------------------------------------------------------------------
# 3. A writer running when the reader took its entries in, rolled back
#    before the publish.
# ---------------------------------------------------------------------------
$h = holder();
my $w = $node->background_psql('postgres');
$w->query_safe('BEGIN');
$w->query_safe(q{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 940400000 + g, 9401001, 9401002, 'TAP_CARRY' FROM generate_series(1, 5) g});
$w->query_safe(q{DELETE FROM pdb_edges WHERE edge_id = 940100009});
fill(6000);
is($read->(), $fresh->(), 'rolled back: the reader passes the running writer');
$w->query_safe('ROLLBACK');
$w->quit;
mixed(6);
cmp_ok(build_held(), '>', 10000, 'rolled back: the build leaves the writes after the snapshot out');
is($read->(), $fresh->(), 'rolled back: on the new base the reader answers as a fresh build does');
release($h);

# With nothing held, the base takes it all and both read the same.
is(build_held(), '0', 'a build after the snapshots end holds nothing back');
is($read->(), $fresh->(), 'and the reader answers from the base');

$reader->quit;
$node->stop;
done_testing();
