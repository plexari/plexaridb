# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# Every index on the graph tables, scanned while the store holds writes not
# yet merged into its base (a fold segment), returns the rows a sequential
# scan returns.  For each index of pdb_nodes, pdb_edges_topology and
# pdb_edge_payload the test draws a predicate per value the table holds in
# the index's first column (equality, or containment for an array or jsonb
# column), and reads it three ways: sequential scan, index scan, bitmap
# scan.  The rows must be the same, and the index scan must have been
# planned on an index of that table.
#
# plexaridb.segmented_store is SIGHUP-scoped, so this runs on a cluster of
# its own.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('index_under_segment');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "plexaridb.segmented_store = on");
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
my $q = sub { $node->safe_psql('postgres',
    "SET search_path = plexaridb, public, pg_catalog;\n" . $_[0]) };

$q->(q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (59001, 'IdxA', ARRAY['IdxA'], '{"k": 1, "t": "x"}'),
        (59002, 'IdxA', ARRAY['IdxA'], '{"k": 2, "t": "x"}'),
        (59003, 'IdxB', ARRAY['IdxB', 'IdxC'], '{"k": 3, "t": "y"}'),
        (59004, 'IdxB', ARRAY['IdxB'], '{"k": 4}'),
        (59005, 'IdxA', ARRAY['IdxA'], '{"k": 5, "t": "y"}');
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
        (959001, 59001, 59002, 'IDXR', '{"w": 1}'),
        (959002, 59001, 59003, 'IDXR', '{"w": 2}'),
        (959003, 59002, 59003, 'IDXS', '{}'),
        (959004, 59003, 59004, 'IDXR', '{"w": 4}'),
        (959005, 59004, 59001, 'IDXS', '{"w": 5}');
    SELECT pdb_graph_store_build();
});

# Written after the build and folded into a segment: relationships added
# from nodes the base holds and from a new node, one removed, one whose
# properties changed; a node added, one whose properties changed.
$q->(q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (59006, 'IdxB', ARRAY['IdxB'], '{"k": 6, "t": "x"}');
    UPDATE pdb_nodes SET properties = '{"k": 20, "t": "z"}' WHERE node_id = 59002;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
        (959010, 59001, 59005, 'IDXR', '{"w": 10}'),
        (959011, 59006, 59001, 'IDXS', '{}'),
        (959012, 59002, 59006, 'IDXR', '{"w": 12}');
    DELETE FROM pdb_edges WHERE edge_id = 959004;
    UPDATE pdb_edges SET properties = '{"w": 30}' WHERE edge_id = 959003;
});
ok($q->('SELECT pdb_graph_store_minor_fold()') > 0, 'the writes fold into a segment');
like($q->('SELECT pdb_graph_store_info()'), qr/delta_pending=0,/,
     'nothing is left in the delta: the segment alone holds the writes');

# Each index of the graph tables, its table and its first column's name
# and type.
my @indexes = map { [split /\|/] } split /\n/, $q->(q{
    SELECT i.indexrelid::regclass, c.relname, a.attname, format_type(a.atttypid, a.atttypmod)
      FROM pg_index i
      JOIN pg_class c ON c.oid = i.indrelid
      JOIN pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[0]
     WHERE c.relname IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload')
       AND c.relnamespace = 'plexaridb'::regnamespace
       AND i.indkey[0] <> 0
     ORDER BY 1});
ok(@indexes >= 5, 'the graph tables carry indexes to check (' . scalar(@indexes) . ')');

my %mode = (
    seq    => 'SET enable_indexscan = off; SET enable_bitmapscan = off; SET enable_indexonlyscan = off;',
    index  => 'SET enable_seqscan = off; SET enable_bitmapscan = off; SET enable_indexonlyscan = off;',
    bitmap => 'SET enable_seqscan = off; SET enable_indexscan = off; SET enable_indexonlyscan = off;',
);

foreach my $ix (@indexes) {
    my ($index, $table, $col, $type) = @$ix;
    # the predicates: one per value the table holds in the column
    my $preds;
    if ($type =~ /\[\]$/) {
        $preds = $q->(qq{SELECT DISTINCT format('%I \@> ARRAY[%L]::text[]', '$col', v)
                           FROM $table, unnest($col) v ORDER BY 1});
    } elsif ($type eq 'jsonb') {
        $preds = $q->(qq{SELECT DISTINCT format('%I \@> %L::jsonb', '$col', jsonb_build_object(k, v))
                           FROM $table, jsonb_each($col) e(k, v) ORDER BY 1});
    } else {
        $preds = $q->(qq{SELECT DISTINCT format('%I = %L', '$col', $col) FROM $table ORDER BY 1});
    }
    my @preds = grep { length } split /\n/, $preds;
    my ($bad, $planned) = (0, 0);
    foreach my $p (@preds) {
        my $sql = qq{SELECT coalesce(string_agg(t::text, ';' ORDER BY t::text), '') FROM $table t WHERE $p};
        my %got;
        $got{$_} = $q->($mode{$_} . "\n" . $sql) foreach keys %mode;
        my $plan = $q->($mode{index} . "\nEXPLAIN (COSTS OFF) SELECT * FROM $table t WHERE $p");
        $planned++ if $plan =~ /Index Scan/;
        if ($got{index} ne $got{seq} || $got{bitmap} ne $got{seq}) {
            $bad++;
            diag("$index: $p\n  seq:    $got{seq}\n  index:  $got{index}\n  bitmap: $got{bitmap}");
        }
    }
    is($bad, 0, "$index: every index and bitmap scan returns the sequential scan's rows ("
       . scalar(@preds) . " predicates)");
    ok($planned > 0, "$index: the planner put a predicate on an index scan");
}

# Writes by address under the segment: a base relationship removed and one
# changed, each found through an index scan, then every row read back the
# three ways.
my $writes = $q->($mode{index} . q{
    DELETE FROM pdb_edges_topology WHERE edge_id = 959001;
    UPDATE pdb_edges SET properties = '{"w": 50}' WHERE edge_id = 959005;
    SELECT (SELECT count(*) FROM pdb_edges_topology WHERE edge_id = 959001) || '|' ||
           (SELECT properties::text FROM pdb_edges WHERE edge_id = 959005);
});
is($writes, '0|{"w": 50}', 'a base relationship is deleted and updated by address under the segment');
foreach my $table ('pdb_edges_topology', 'pdb_edge_payload') {
    my %got;
    $got{$_} = $q->($mode{$_} . "\nSELECT coalesce(string_agg(t::text, ';' ORDER BY t::text), '') FROM $table t WHERE "
                    . ($table eq 'pdb_edges_topology' ? 'from_node' : 'edge_id') . " = ANY(ARRAY[59001, 59002, 59004, 959003, 959005])")
        foreach keys %mode;
    is($got{index}, $got{seq}, "$table after the writes: the index scan returns the sequential scan's rows");
    is($got{bitmap}, $got{seq}, "$table after the writes: the bitmap scan returns the sequential scan's rows");
}

# The three ways a predicate reads, as one string each.
my $three = sub {
    my ($table, $pred) = @_;
    my %got;
    $got{$_} = $q->($mode{$_} . "\nSELECT coalesce(string_agg(t::text, ';' ORDER BY t::text), '') FROM $table t WHERE $pred")
        foreach keys %mode;
    return \%got;
};
my $same = sub {
    my ($table, $pred, $what) = @_;
    my $got = $three->($table, $pred);
    is($got->{index}, $got->{seq}, "$what: the index scan returns the sequential scan's rows");
    is($got->{bitmap}, $got->{seq}, "$what: the bitmap scan returns the sequential scan's rows");
    return $got->{seq};
};

# The relationship the first segment removed does not come back, by its id
# or by its target.
is($same->('pdb_edges_topology', 'edge_id = 959004', 'the removed relationship by id'), '',
   'the removed relationship is not read by id');
unlike($same->('pdb_edges_topology', 'to_node = 59004', 'the removed relationship by target'),
       qr/959004/, 'the removed relationship is not read by its target');

# A relationship moved to another target, the move folded into a segment:
# only the new version is read, by source, by either target and by id.
$q->(q{SELECT pdb_graph_store_minor_fold()});
$q->(q{UPDATE pdb_edges_topology SET to_node = 59005 WHERE edge_id = 959002});
ok($q->('SELECT pdb_graph_store_minor_fold()') > 0, 'the move folds into a segment');
like($q->('SELECT pdb_graph_store_info()'), qr/delta_pending=0,/, 'the segments alone hold the move');
my $by_id = $same->('pdb_edges_topology', 'edge_id = 959002', 'the moved relationship by id');
like($by_id, qr/^\(959002,59001,59005,/, 'the moved relationship reads once, at its new target');
like($same->('pdb_edges_topology', 'from_node = 59001', 'the moved relationship by source'),
     qr/^(?!.*959002,59001,59003).*959002,59001,59005/, 'by source: the new version and not the old');
unlike($same->('pdb_edges_topology', 'to_node = 59003', 'the old target'), qr/959002/,
       'by the old target: not read');
like($same->('pdb_edges_topology', 'to_node = 59005', 'the new target'), qr/959002/,
     'by the new target: read');

# A relationship that lives only in a segment (added after the build and
# folded), deleted and another updated, each found by index; then read
# back every way.
my $seg_writes = $q->($mode{index} . q{
    DELETE FROM pdb_edges_topology WHERE edge_id = 959010;
    UPDATE pdb_edges SET properties = '{"w": 120}' WHERE edge_id = 959012;
    SELECT (SELECT count(*) FROM pdb_edges_topology WHERE edge_id = 959010) || '|' ||
           (SELECT properties::text FROM pdb_edges WHERE edge_id = 959012);
});
is($seg_writes, '0|{"w": 120}', 'a segment-only relationship is deleted and updated by address');
is($same->('pdb_edges_topology', 'edge_id = 959010', 'the deleted segment relationship by id'), '',
   'the deleted segment relationship is not read');
unlike($same->('pdb_edges_topology', 'from_node = 59001', 'the deleted segment relationship by source'),
       qr/959010/, 'the deleted segment relationship is not read by its source');
like($same->('pdb_edge_payload', 'edge_id = 959012', 'the updated segment relationship'),
     qr/120/, 'the updated segment relationship reads its new properties');

$node->stop;
done_testing();
