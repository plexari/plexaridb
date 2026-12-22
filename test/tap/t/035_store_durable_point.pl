# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 035_store_durable_point.pl — the store's journal after a crash.
#
# Every flush of the journal writes a durable point: the position up to
# which the journal, the blob records its entries name and the WAL to its
# last entry are on disk.  Every start cuts the journal back to it, and
# redo refills what was committed from the WAL.  A segment's header carries
# the last LSN before it, so redo after a crash at a segment's start does
# not append the segment before it again.  So:
#
#   1. entries the kernel wrote back before their WAL reached the disk -- a
#      transaction that never committed, whose xid recovery hands out again
#      -- are gone after the restart, with or without redo, and the
#      transaction that reuses the xid does not bring them to life;
#   2. a crash right after a roll re-appends nothing the segment before
#      holds: no duplicate entries over a base built since the checkpoint;
#   3. TRUNCATE then a crash brings nothing truncated back;
#   4. commits after a clean restart move the point, so a crash after a
#      checkpoint keeps them;
#   5. a crash after a build keeps every acknowledged write;
#   6. concurrent writers' entries are in LSN order in the file.
#
# The janitor is off so nothing rebuilds behind the test's back; segments
# roll at 1 MB so the tests can reach a roll.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;

# CRC-32C, as the journal's entries carry it (PostgreSQL's pg_crc32c).
my @crc_table;
for my $i (0 .. 255)
{
    my $c = $i;
    $c = ($c & 1) ? (($c >> 1) ^ 0x82F63B78) : ($c >> 1) for 1 .. 8;
    $crc_table[$i] = $c;
}

sub crc32c
{
    my ($buf) = @_;
    my $c = 0xFFFFFFFF;
    $c = $crc_table[($c ^ $_) & 0xFF] ^ ($c >> 8) for unpack('C*', $buf);
    return $c ^ 0xFFFFFFFF;
}

my $ENTRY = 'L c c s q q q Q L L';    # xid op in_default edge_type from to id lsn crc graph

my $oid;    # the postgres database's: the files are read with the server down too

sub segments
{
    my ($node) = @_;
    return sort glob($node->data_dir . "/pdb_csr/plexaridb_graph_store_${oid}_1.delta.[0-9]*");
}

# One segment: its header (16 bytes when its version field is 3; 24 when
# it is 4, with the watermark; 48 when it is 5, the watermark followed by
# the store identity and its record's LSN) and its entries.
sub read_segment
{
    my ($path) = @_;
    open(my $fh, '<:raw', $path) or die "$path: $!";
    local $/;
    my $buf = <$fh>;
    close($fh);
    my ($magic, $version, $seq) = unpack('L L L', $buf);
    my $hsize = $version == 3 ? 16 : $version == 4 ? 24 : 48;
    my $wm = $version == 3 ? 0 : unpack('Q', substr($buf, 16, 8));
    my @e;
    for (my $off = $hsize; $off + 48 <= length($buf); $off += 48)
    {
        my ($xid, $op, $indef, $etype, $from, $to, $id, $lsn, $crc, $gid) =
            unpack($ENTRY, substr($buf, $off, 48));
        push @e, { xid => $xid, op => $op, indef => $indef, etype => $etype,
                   from => $from, to => $to, id => $id, lsn => $lsn, gid => $gid };
    }
    return { version => $version, seq => $seq, watermark => $wm, entries => \@e,
             hsize => $hsize };
}

sub all_entries
{
    my ($node) = @_;
    return map { @{ read_segment($_)->{entries} } } segments($node);
}

sub lsn_num
{
    my ($text) = @_;
    my ($hi, $lo) = split('/', $text);
    return hex($hi) * 4294967296 + hex($lo);
}

my $node = PostgreSQL::Test::Cluster->new('durable');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
plexaridb.csr_journal_segment_mb = 1
});
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
$oid = $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = 'postgres'");
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(g, 'TapDp', jsonb_build_object('k', g)) FROM generate_series(1, 40) g;
    SELECT pdb_create_edge(1, 2, 'tap_dp');
});
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

my $edges = sub {
    my ($type) = @_;
    return $node->safe_psql('postgres',
        "SELECT count(*) FROM pdb_edges WHERE edge_type = '$type'");
};

# ---------------------------------------------------------------------------
# 1. An entry ahead of its WAL: appended to the journal by hand after a
#    crash, as the kernel's writeback leaves one when the WAL of a
#    transaction that never committed did not reach the disk.  Its xid is
#    past any recovery hands out next, and its LSN past the end of WAL.
#    Both with redo (writes after the last checkpoint) and without ("redo
#    is not required": a checkpoint, then nothing).
# ---------------------------------------------------------------------------
for my $variant ('redo', 'no redo')
{
    my $type = $variant eq 'redo' ? 'tap_orphan_redo' : 'tap_orphan_quiet';
    $node->safe_psql('postgres', "SELECT pdb_create_edge(3, 4, '$type')");
    $node->safe_psql('postgres', 'CHECKPOINT') if $variant eq 'no redo';
    my $next_xid = $node->safe_psql('postgres',
        'SELECT txid_current()') + 0;
    my $insert = lsn_num($node->safe_psql('postgres', 'SELECT pg_current_wal_insert_lsn()'));
    $node->safe_psql('postgres', 'CHECKPOINT') if $variant eq 'no redo';
    $node->kill9;

    # The orphan copies the edge just written (its type id, its fields) under
    # a new edge id, a later xid and an LSN past the end of WAL.
    my @segs = segments($node);
    my ($model) = grep { $_->{op} == 1 } reverse(all_entries($node));
    my $orphan_xid = $next_xid + 5;
    my $entry = pack($ENTRY, $orphan_xid, 1, $model->{indef}, $model->{etype},
                     5, 6, 9350001 + ($variant eq 'redo' ? 0 : 1),
                     $insert + 1024 * 1024, 0, $model->{gid});
    my $crc = crc32c($entry);
    $entry = pack($ENTRY, $orphan_xid, 1, $model->{indef}, $model->{etype},
                  5, 6, 9350001 + ($variant eq 'redo' ? 0 : 1),
                  $insert + 1024 * 1024, $crc, $model->{gid});
    open(my $fh, '>>:raw', $segs[-1]) or die "$segs[-1]: $!";
    print $fh $entry;
    close($fh);

    my $logpos = -s $node->logfile;
    start_after_crash($node);
    my $log = slurp_file($node->logfile, $logpos);
    like($log, qr/cut 1 entries past its durable point/,
         "$variant: the start cut the entry ahead of its WAL");
    ok(!(grep { $_->{xid} == $orphan_xid } all_entries($node)),
       "$variant: the journal holds no entry of the forgotten transaction");

    # Hand out xids up to and past the orphan's, each committed, before the
    # store is read: the transaction that reuses it commits.
    for (my $x = $node->safe_psql('postgres', 'SELECT txid_current()') + 0;
         $x <= $orphan_xid; $x++)
    {
        $node->safe_psql('postgres', 'SELECT txid_current()');
    }
    is($node->safe_psql('postgres',
           "SELECT count(*) FROM pdb_edges WHERE edge_id IN (9350001, 9350002)"),
       '0', "$variant: the xid's new transaction committed, and no edge came of the old one");
    is($edges->($type), '1', "$variant: the committed edge before the crash is there");
}

# ---------------------------------------------------------------------------
# 2. A crash right after a roll.  A checkpoint, edges, a node load that
#    rolls the 1 MB segment at its end, a build (its base at the new
#    segment's start), then the crash: redo replays from the checkpoint,
#    and the new segment's watermark says the one before holds it all.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', 'CHECKPOINT');
$node->safe_psql('postgres', q{
    SELECT pdb_create_edge(g, g + 1, 'tap_roll') FROM generate_series(10, 19) g;
});
my $segs_before = scalar(segments($node));
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 9360000 + g, 'TapRoll', ARRAY['TapRoll'], jsonb_build_object('k', g)
      FROM generate_series(1, 23000) g;
});
my @after_roll = segments($node);
cmp_ok(scalar(@after_roll), '>', $segs_before, 'the load rolled the journal');
is(scalar(@{ read_segment($after_roll[-1])->{entries} }), 0,
   'the roll left the new segment empty');
ok(read_segment($after_roll[-1])->{watermark} > 0,
   'and its header carries the last LSN before it');
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$node->kill9;
start_after_crash($node);
is($edges->('tap_roll'), '10', 'after the crash: ten edges, none twice');
is($node->safe_psql('postgres',
       "SELECT count(*) FROM pdb_nodes WHERE node_labels @> ARRAY['TapRoll']"),
   '23000', 'after the crash: every loaded node once');
$node->safe_psql('postgres',
    "DELETE FROM pdb_edges WHERE edge_type = 'tap_roll' AND from_node = 10");
is($edges->('tap_roll'), '9', 'a delete after the crash takes its edge away');
{
    # An edge is journaled once each way (from -> to and to -> from).
    my %adds;
    $adds{"$_->{id}:$_->{from}:$_->{to}"}++ for grep { $_->{op} == 1 } all_entries($node);
    ok(!(grep { $_ > 1 } values %adds), 'no edge is added twice in the journal');
}

# ---------------------------------------------------------------------------
# 3. TRUNCATE, then a crash.  TRUNCATE rolls the journal, and the roll's
#    record says it is a TRUNCATE's; redo replays the edges before it, and
#    the watermark keeps them out of the new segment.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', 'CHECKPOINT');
$node->safe_psql('postgres', q{
    SELECT pdb_create_edge(20, 21, 'tap_trunc');
    SELECT pdb_create_edge(21, 22, 'tap_trunc');
});
$node->safe_psql('postgres', q{
    TRUNCATE pdb_edges_topology, pdb_edge_payload, pdb_nodes, pdb_node_graphs,
             pdb_edge_scope CASCADE;
});
$node->kill9;
start_after_crash($node);
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges'), '0',
   'after TRUNCATE and a crash: no edge comes back');
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '0',
   'after TRUNCATE and a crash: no node comes back');

# ---------------------------------------------------------------------------
# 4. A clean restart, commits, a checkpoint, more commits, a crash: the
#    commits after the restart moved the durable point, so the cut at the
#    next start keeps them all.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(g, 'TapDp', jsonb_build_object('k', g)) FROM generate_series(1, 40) g;
    SELECT pdb_create_edge(1, 2, 'tap_clean');
});
$node->restart;
$node->safe_psql('postgres', "SELECT pdb_create_edge(2, 3, 'tap_clean')");
$node->safe_psql('postgres', 'CHECKPOINT');
$node->safe_psql('postgres', "SELECT pdb_create_edge(3, 4, 'tap_clean')");
$node->kill9;
start_after_crash($node);
is($edges->('tap_clean'), '3', 'every commit after a clean restart survives a crash');

# ---------------------------------------------------------------------------
# 5. A build between commits, then a crash.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', "SELECT pdb_create_edge(4, 5, 'tap_build')");
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$node->safe_psql('postgres', "SELECT pdb_create_edge(5, 6, 'tap_build')");
$node->kill9;
start_after_crash($node);
is($edges->('tap_build'), '2', 'a build between commits, a crash: both edges');
is($node->safe_psql('postgres', q{
       SELECT count(*) FROM pdb_cypher('MATCH (a)-[r:tap_build]->(b) RETURN r')}),
   '2', 'and the store reads both');

# ---------------------------------------------------------------------------
# 6. Concurrent writers: the file's order is LSN order.
# ---------------------------------------------------------------------------
$node->pgbench('--no-vacuum --client=8 --jobs=4 --time=3', 0, [qr{processed}], [qr{}],
    'eight concurrent writers',
    { 'tap_lsn_order' => q{\set a random(1, 39)
SELECT pdb_create_edge(:a, :a + 1, 'tap_concurrent');
} });
{
    my @lsns = map { $_->{lsn} } grep { $_->{lsn} != 0 } all_entries($node);
    my $bad = 0;
    for my $i (1 .. $#lsns)
    {
        $bad++ if $lsns[$i] <= $lsns[$i - 1];
    }
    cmp_ok(scalar(@lsns), '>', 100, 'the writers journaled ' . scalar(@lsns) . ' entries');
    is($bad, 0, 'every entry has a higher LSN than the one before it in the file');
}

$node->stop;
done_testing();
