# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A fold segment or a projection file put together from two writes is not
# read, and neither is a fold segment written over another base.
#
# pg_rewind --source-server copies each file of a running server with one
# pg_read_binary_file call per megabyte, and each call opens the file
# again.  Fold segments and projections are published by a rename, as the
# store's base is (084_store_torn_base.pl), so a write between two calls
# leaves a copy with the old file's beginning and the new one's rest.  It
# also copies the base and its segments one after another, so a segment may
# come from before a build whose base the copy holds.
#
# Each round below replaces relationships by new ones between the same
# nodes, so the files keep their sizes and the base its counts.  The first
# round's relationships are among the first half of the nodes and are
# replaced once more before the next build; the last round's are among the
# second half.  So the first segment beside the later base would bring back
# relationships that were deleted, and the two segments put together would
# give one half's nodes the other half's relationships.  The answers before
# the copy are the reference.  The store's journal still holds what a segment was written
# from, so a segment that is not read changes no answer; a projection is
# not found, and is created again.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $chunk = 1024 * 1024;        # pg_rewind's CHUNK_SIZE

my $node = PostgreSQL::Test::Cluster->new('torn_beside');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_janitor_enabled = off
plexaridb.segmented_store = on
});
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapBeside', ARRAY['TapBeside'] FROM generate_series(965001, 975000) i;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 1000000 + half * 100000 + i, 965001 + half * 5000 + (i % 5000),
           965001 + half * 5000 + ((i * 7 + i / 5000) % 5000), 'TAP_BESIDE'
    FROM generate_series(0, 1) half, generate_series(1, 50000) i;
});

my $oid = $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = 'postgres'");
my $role = $node->safe_psql('postgres', 'SELECT oid FROM pg_roles WHERE rolname = current_user');
my $seg = $node->data_dir . "/pdb_csr/plexaridb_graph_store_${oid}_1.bin.seg1";
my $proj = $node->data_dir . "/plexaridb_projections/plexaridb_projection_${oid}_${role}_beside.bin";

sub spew
{
    open(my $fh, '>:raw', $_[0]) or die "cannot write $_[0]: $!";
    print $fh $_[1];
    close($fh) or die "cannot close $_[0]: $!";
    chmod 0600, $_[0];
}

# 20000 relationships, those with the ids after $from, go; as many come
# between the same nodes, with the ids after $to.
sub replace_edges
{
    my ($from, $to) = @_;
    $node->safe_psql('postgres', qq{
        CREATE TEMP TABLE gone AS
            SELECT edge_id, from_node, to_node FROM pdb_edges_topology
             WHERE edge_id > $from AND edge_id <= $from + 20000;
        DELETE FROM pdb_edges_topology WHERE edge_id IN (SELECT edge_id FROM gone);
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        SELECT edge_id - $from + $to, from_node, to_node, 'TAP_BESIDE' FROM gone ORDER BY edge_id;
    });
}

my $sum = q{SELECT count(*) || '/' || sum(edge_id::numeric) || '/' ||
                   sum(edge_id::numeric * from_node + to_node)
              FROM pdb_edges_topology};
my $out_ids = q{SELECT sum(r) FROM (SELECT (SELECT sum(e.edge_id) FROM pdb_edges_topology e
                 WHERE e.from_node = n) r FROM generate_series(965001, 975000, 50) n) x};
my $cypher = q{SELECT * FROM pdb_cypher('MATCH ()-[r]->() RETURN count(r)')};

# ---- fold segments ----
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
replace_edges(1000000, 2000000);
cmp_ok($node->safe_psql('postgres', 'SELECT pdb_graph_store_minor_fold()'), '>', 0,
       'the first round is folded into a segment');
my $old = slurp_file($seg);

replace_edges(2000000, 2500000);
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
ok(!-e $seg, 'the build takes the segment in');
replace_edges(1100000, 3000000);
cmp_ok($node->safe_psql('postgres', 'SELECT pdb_graph_store_minor_fold()'), '>', 0,
       'the last round is folded into a segment');
my $new = slurp_file($seg);

is(length($new), length($old), 'the two segments have one size');
isnt($new, $old, 'and different entries');
my $last = int((length($new) - 1) / $chunk);
cmp_ok($last, '>=', 2, 'a segment takes several of pg_rewind\'s reads');

my @want = map { $node->safe_psql('postgres', $_) } ($sum, $out_ids, $cypher);
$node->stop;

sub segment_case
{
    my ($what, $bytes, $reason) = @_;
    spew($seg, $bytes);
    my $at = -s $node->logfile;
    $node->start;
    is($node->safe_psql('postgres', $sum), $want[0], "$what: a scan answers as the source did");
    is($node->safe_psql('postgres', $out_ids), $want[1], "$what: so do the nodes' own runs");
    is($node->safe_psql('postgres', $cypher), $want[2], "$what: and Cypher");
    like(slurp_file($node->logfile, $at), $reason, "$what: the log says why it is not read")
        if defined $reason;
    $node->stop;
}

segment_case('the source\'s segment', $new, undef);
segment_case("a segment written again after read $_",
             substr($old, 0, $_ * $chunk) . substr($new, $_ * $chunk),
             qr/its beginning and its end are from two different builds/)
    for (1, $last);
segment_case('the segment of the base before', $old, qr/does not match the mapped base/);
segment_case('a segment cut short', substr($new, 0, length($new) - 8), qr/fold segment .* is not read/);

# A build over a segment that is not read takes the journal's changes in.
spew($seg, substr($old, 0, $chunk) . substr($new, $chunk));
$node->start;
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($node->safe_psql('postgres', $sum), $want[0], 'a build beside a torn segment keeps every change');
ok(!-e $seg, 'and removes the segment');

# ---- projections ----
my $create = q{SELECT (pdb_mem_project('beside', '{"node_types": "TapBeside"}'))->>'edge_count'};
my $stats = q{SELECT (pdb_mem_project_stats('beside'))->>'edge_count'};
my $rank = q{SELECT count(*) FROM pdb_mem_project_list() WHERE projection_name = 'beside'};

my $edges = $node->safe_psql('postgres', $create);
$old = slurp_file($proj);
# Another projection of the same size: every weight differs.
$node->safe_psql('postgres', q{UPDATE pdb_edges SET weight = 5 WHERE edge_type = 'TAP_BESIDE'});
is($node->safe_psql('postgres', $create), $edges, 'the projection is created again');
$new = slurp_file($proj);
is(length($new), length($old), 'the two projections have one size');
$last = int((length($new) - 1) / $chunk);
cmp_ok($last, '>=', 2, 'a projection takes several of pg_rewind\'s reads');
$node->stop;

for my $cut (1, $last)
{
    spew($proj, substr($old, 0, $cut * $chunk) . substr($new, $cut * $chunk));
    my $at = -s $node->logfile;
    $node->start;
    my ($rc, $out, $err) = $node->psql('postgres', $stats);
    like($err, qr/projection 'beside' not found/,
         "a projection created again after read $cut is not found");
    is($node->safe_psql('postgres', $rank), '0', "after read $cut: nor listed");
    like(slurp_file($node->logfile, $at),
         qr/its beginning and its end are from two different builds/,
         "after read $cut: the log says why");
    is($node->safe_psql('postgres', $create), $edges, "after read $cut: it can be created again");
    is($node->safe_psql('postgres', $stats), $edges, "after read $cut: and is then read");
    $node->stop;
}

spew($proj, substr($new, 0, length($new) - 4096));
$node->start;
my ($rc, $out, $err) = $node->psql('postgres', $stats);
like($err, qr/projection 'beside' not found/, 'a projection cut short is not found');
$node->stop;

spew($proj, $new);
$node->start;
is($node->safe_psql('postgres', $stats), $edges, 'the source\'s projection is read');
$node->stop;

# ---- the journal a segment was written from is kept ----
# A build does not read segments: it reads the journal from the base's own
# position, and so does a server whose segment is not read.  Retention keeps
# the journal from there on, however little plexaridb.csr_journal_keep_mb and
# plexaridb.csr_pin_journal_max_mb allow below the base.
my $keep = PostgreSQL::Test::Cluster->new('kept_journal');
$keep->init;
$keep->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_janitor_enabled = off
plexaridb.segmented_store = on
plexaridb.csr_journal_segment_mb = 1
plexaridb.csr_journal_keep_mb = 0
plexaridb.csr_pin_journal_max_mb = 0
});
$keep->start;
$keep->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$keep->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
$keep->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapKept', ARRAY['TapKept'] FROM generate_series(955001, 956000) i});
$keep->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
for my $round (1 .. 6)
{
    $keep->safe_psql('postgres', qq{
        INSERT INTO pdb_edges (from_node, to_node, edge_type)
        SELECT 955001 + (i % 1000), 955001 + ((i * 7) % 1000), 'TAP_KEPT'
        FROM generate_series(1, 20000) i});
    $keep->safe_psql('postgres', 'SELECT pdb_graph_store_minor_fold()') if $round <= 3;
}
$sum = q{SELECT count(*) || '/' || sum(edge_id::numeric * from_node + to_node)
           FROM pdb_edges_topology};
my $kept = $keep->safe_psql('postgres', $sum);
like($kept, qr{^120000/}, 'every relationship is read through the segments');
($rc, $out, $err) = $keep->psql('postgres', 'SELECT pdb_graph_store_build()');
is($rc, 0, 'a build after folds and journal rolls has the journal it needs') or diag($err);
is($keep->safe_psql('postgres', $sum), $kept, 'and keeps every relationship');

# ---- a segment of the version before is still read ----
# The engine that wrote it could have pruned the journal behind it, so its
# file may be the only copy of its changes.  A planted segment is like that:
# the journal never held its relationship.
my $peek = 'SELECT 955999 = ANY(pdb_graph_store_segment_peek(955500))';
is($keep->safe_psql('postgres', $peek), 'f', 'the relationship to plant is not there');
my $planted = $keep->safe_psql('postgres', q{
    SELECT pdb_graph_store_segment_plant(955500, 955999,
        (SELECT pdb_edge_type_id('TAP_KEPT')), 9999999, 1)});
is($keep->safe_psql('postgres', $peek), 't', 'the planted segment is read');
$keep->stop;
my $v3 = slurp_file($planted);
substr($v3, 4, 4) = pack('L', 3);       # GsSegmentHeader.version
substr($v3, 28, 4) = pack('L', 0);      # its build_id
substr($v3, 36, 4) = pack('L', 0);      # its base's build id
spew($planted, substr($v3, 0, length($v3) - 8));
$keep->start;
is($keep->safe_psql('postgres', $peek), 't', 'and so is the same segment in the version before');
$keep->stop;

done_testing();
