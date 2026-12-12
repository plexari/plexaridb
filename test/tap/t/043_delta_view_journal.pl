# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 043_delta_view_journal.pl -- the delta view's index past a dropped buffer,
# under a concurrent writer.
#
# Once the shared buffer overflows, the journal is the delta, and a build of
# the index reads every entry since the base.  Under concurrent writers that
# cannot run per commit.  So, as over the buffer, a view with the snapshot
# the index serves reuses it, however the tail moved, and a view opened
# while a holder reads the index takes a clone extended by the new entries.
#
# Each scenario starts from a fresh fixture: a base, then one transaction
# that overflows the buffer (shown: the store reports stale), then a few
# relationships to read.  The cluster's buffer is the smallest allowed so that overflowing
# it is cheap.  The reader's build counter moves once a scenario, at its
# first read, so nothing after it rebuilt the delta, and the answers show
# each snapshot its own rows.
#
# A clone shares the index's entry arrays and copies only its position
# arrays: the cursor that holds the index goes on reading the entries while
# the clone appends past them.  A table scan's cursor reads each owner's
# edges through the held index as it reaches the owner, so the rows it
# fetches after the clone are the held index's.  The clone appends where
# the shared array has no room (the index just built: copied into an array
# of its own) and where it has (the index grown by an extension: appended
# in place, beside the rows the cursor still reads); and the index left
# after the cursor closes still reads every edge.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('viewjournal');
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
# A result's rows in one order, whatever order the scan gave them.
sub sorted { return join(' ', sort split /\s+/, trim(shift)); }

my $edges_sql  = 'SELECT count(*) FROM pdb_edges WHERE from_node = 943003';
my $owners_sql = 'SELECT count(*) FROM pdb_edges WHERE from_node BETWEEN 943005 AND 943008';
my $builds_sql = 'SELECT pdb_delta_index_builds()';

$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapViewJournal', ARRAY['TapViewJournal'] FROM generate_series(943001, 943008) i;
});

sub fixture
{
    my ($name) = @_;
    $node->safe_psql('postgres', 'DELETE FROM pdb_edges WHERE edge_id BETWEEN 943000000 AND 943999999');
    $node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
    # One relationship more than half the capacity overflows the buffer.
    $node->safe_psql('postgres', q{
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        SELECT 943500000 + g, 943001, 943002, 'tap_view_journal'
          FROM generate_series(1, current_setting('plexaridb.delta_capacity')::int / 2 + 100) g;
    });
    is($node->safe_psql('postgres', 'SELECT stale FROM pdb_graph_store_health()'), 't',
       "$name: fixture: the delta is past the buffer");
    $node->safe_psql('postgres', q{
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
            (943460001, 943003, 943004, 'tap_view_journal'),
            (943460002, 943003, 943004, 'tap_view_journal'),
            (943460003, 943003, 943004, 'tap_view_journal');
    });
    $node->safe_psql('postgres', q{
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        SELECT 943461000 + g, 943005 + (g % 4), 943004, 'tap_view_journal'
          FROM generate_series(1, 8) g;
    });
}

my $next_write = 943470000;
sub write_edge
{
    my ($from) = @_;
    $next_write++;
    $node->safe_psql('postgres', qq{
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        VALUES ($next_write, $from, 943004, 'tap_view_journal')});
    return $next_write;
}

# One reader for the whole test; its counters are its own.
my $s1 = $node->background_psql('postgres');
my $q = sub { return trim($s1->query_safe(shift)); };
my $scan_cursor = q{DECLARE s CURSOR FOR SELECT edge_id FROM pdb_edges_topology
                     WHERE from_node BETWEEN 943005 AND 943008};
my @owner_edges = map { 943461000 + $_ } 1 .. 8;

# ---------------------------------------------------------------------------
# 1. The same snapshot after a commit moved the tail: the index is reused,
#    and the snapshot keeps its rows.  A new snapshot extends it and sees
#    the edge.
# ---------------------------------------------------------------------------
fixture('same snapshot');
$q->('BEGIN ISOLATION LEVEL REPEATABLE READ');
my $b = $q->($builds_sql);
is($q->($edges_sql), 3, 'same snapshot: the reader sees the three relationships');
is($q->($builds_sql), $b + 1, 'same snapshot: and built its index of the journal once');
write_edge(943003);
is($q->($edges_sql), 3, 'same snapshot: after a commit it keeps its rows');
is($q->($builds_sql), $b + 1, 'same snapshot: without building');
is($q->('SELECT pdb_delta_index_reuses() > 0'), 't', 'same snapshot: the index was reused');
$q->('COMMIT');
is($q->($edges_sql), 4, 'same snapshot: a new snapshot sees the commit');
is($q->($builds_sql), $b + 1, 'same snapshot: by extending the index');

# ---------------------------------------------------------------------------
# 2. A cursor holds the index when a new snapshot opens a view: the new
#    snapshot reads the commit through a clone, and the cursor finishes on
#    what it held.
# ---------------------------------------------------------------------------
fixture('held by a cursor');
$q->('BEGIN ISOLATION LEVEL READ COMMITTED');
$b = $q->($builds_sql);
is($q->($edges_sql), 3, 'held by a cursor: the reader sees the three relationships');
is($q->($builds_sql), $b + 1, 'held by a cursor: and built once');
$q->(q{DECLARE c CURSOR FOR SELECT edge_id FROM pdb_edges_topology
        WHERE from_node = 943003 ORDER BY edge_id});
is($q->('FETCH 1 FROM c'), 943460001, 'held by a cursor: the cursor starts');
write_edge(943003);
is($q->($edges_sql), 4, 'held by a cursor: a new snapshot reads the commit');
is($q->($builds_sql), $b + 1, 'held by a cursor: through a clone, without building');
is(sorted($q->('FETCH ALL FROM c')), '943460002 943460003',
   'held by a cursor: the cursor finishes on its own snapshot');
$q->('CLOSE c');
$q->('COMMIT');

# ---------------------------------------------------------------------------
# 3. A table scan's cursor holds the index just built; the clone's append
#    has no room in the shared array.  The cursor's rest is its own
#    snapshot's rows.
# ---------------------------------------------------------------------------
fixture('scan, index just built');
$q->('BEGIN ISOLATION LEVEL READ COMMITTED');
$q->('SET LOCAL enable_indexscan = off');
$q->('SET LOCAL enable_bitmapscan = off');
$b = $q->($builds_sql);
is($q->($owners_sql), 8, 'scan, index just built: the reader sees the owners\' eight');
is($q->($builds_sql), $b + 1, 'scan, index just built: and built once');
$q->($scan_cursor);
my $first = $q->('FETCH 1 FROM s');
write_edge(943006);
is($q->($owners_sql), 9, 'scan, index just built: a new snapshot reads the commit');
is($q->($builds_sql), $b + 1, 'scan, index just built: without building');
is(sorted($first . ' ' . $q->('FETCH ALL FROM s')), join(' ', @owner_edges),
   'scan, index just built: the cursor reads its own snapshot\'s eight, each once');
$q->('CLOSE s');
$q->('COMMIT');
is($q->($owners_sql), 9, 'scan, index just built: the index left reads every edge');
is($q->($builds_sql), $b + 1, 'scan, index just built: still without building');

# ---------------------------------------------------------------------------
# 4. The index grown by an extension first: the clone appends in place in
#    the array the cursor's index shares.
# ---------------------------------------------------------------------------
fixture('scan, index extended');
$q->('BEGIN ISOLATION LEVEL READ COMMITTED');
$q->('SET LOCAL enable_indexscan = off');
$q->('SET LOCAL enable_bitmapscan = off');
$b = $q->($builds_sql);
is($q->($owners_sql), 8, 'scan, index extended: the reader sees the owners\' eight');
my $before_cursor = write_edge(943006);
is($q->($owners_sql), 9, 'scan, index extended: the index is extended by a commit');
$q->($scan_cursor);
$first = $q->('FETCH 1 FROM s');
write_edge(943006);
is($q->($owners_sql), 10, 'scan, index extended: a new snapshot reads the next commit');
is(sorted($first . ' ' . $q->('FETCH ALL FROM s')), join(' ', @owner_edges, $before_cursor),
   'scan, index extended: the cursor reads its own snapshot\'s nine, each once');
$q->('CLOSE s');
$q->('COMMIT');
is($q->($owners_sql), 10, 'scan, index extended: the index left reads every edge');
is($q->($builds_sql), $b + 1, 'scan, index extended: one build through it all');

# ---------------------------------------------------------------------------
# 5. Another session's build publishes a newer base under the transaction,
#    which keeps the base it began with: its index, read from the journal
#    already, takes the entries since its tail and is not built again.  The
#    transaction after it reads the newer base and builds once.
# ---------------------------------------------------------------------------
fixture('newer base');
$q->('BEGIN ISOLATION LEVEL READ COMMITTED');
$b = $q->($builds_sql);
is($q->($edges_sql), 3, 'newer base: the reader sees the three relationships');
is($q->($builds_sql), $b + 1, 'newer base: and built once');
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
write_edge(943003);
is($q->($edges_sql), 4, 'newer base: the transaction reads the commit after the build');
is($q->($builds_sql), $b + 1, 'newer base: on the base it began with, without building');
$q->('COMMIT');
is($q->($edges_sql), 4, 'newer base: the next transaction reads the same');
is($q->($builds_sql), $b + 2, 'newer base: on the newer base, building once');

$s1->quit;
$node->stop;
done_testing();
