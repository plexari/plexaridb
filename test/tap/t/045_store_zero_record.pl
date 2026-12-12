# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 045_store_zero_record.pl — a version record that reads as zeros.
#
# A block of the version log damaged at rest reads as zeros.  A record is a
# length, a checksum over its bytes, and the bytes, and the checksum of no
# bytes is zero, so a zeroed header would pass as a valid empty record and
# the node would read back with no properties and no error.  The readers
# refuse a length of zero; no writer appends one.
#
#   1. nodes with no properties, and with their properties removed, write
#      records with bytes: every one reads back (a zero-length record would
#      raise);
#   2. a record overwritten with zeros raises on the direct read (read
#      first, with no window) and through a window (read after its
#      neighbour), and its neighbours read back whole.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('zerorecord');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
});
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
my $dboid = $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = 'postgres'");

# The entries of the active journal segment (graph 1): a header (16 bytes
# when its version field is 3, 24 when 4, 48 when 5, whose last 24 bytes
# are the store identity and its record's LSN), then 48-byte entries.  A node version's
# entry names its record: the log's sequence and the offset in it.
sub journal_entries
{
    my @segs = sort glob($node->data_dir
        . "/pdb_csr/plexaridb_graph_store_${dboid}_1.delta.[0-9]*");
    return () unless @segs;
    open(my $fh, '<:raw', $segs[-1]) or die "$segs[-1]: $!";
    local $/;
    my $buf = <$fh>;
    close($fh);
    my @e;
    my (undef, $version) = unpack('L L', $buf);
    for (my $off = ($version == 3 ? 16 : $version == 4 ? 24 : 48); $off + 48 <= length($buf); $off += 48)
    {
        my ($xid, $op, $indef, $etype, $from, $to, $id, $lsn, $crc, $gid) =
            unpack('L c c s q q q Q L L', substr($buf, $off, 48));
        push @e, { op => $op, off => $to, id => $id, seq => $gid };
    }
    return @e;
}


# 1. The writer: versions with no properties, emptied ones and ordinary ones.
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 9451000 + g, 'TapZero', ARRAY['TapZero'], jsonb_build_object('k', 0)
      FROM generate_series(1, 60) g;
    SELECT pdb_graph_store_build() IS NOT NULL;
});
$node->safe_psql('postgres', q{
    UPDATE pdb_nodes SET properties = '{}'::jsonb WHERE node_id BETWEEN 9451001 AND 9451010;
    UPDATE pdb_nodes SET properties = properties - 'k' WHERE node_id BETWEEN 9451011 AND 9451020;
    UPDATE pdb_nodes SET properties = jsonb_build_object('k', node_id - 9451000)
     WHERE node_id BETWEEN 9451021 AND 9451060;
});
my $by_key = 'SET enable_seqscan = off; SET enable_bitmapscan = off;';
my $read = sub {
    my ($id) = @_;
    return "SELECT coalesce(properties ->> 'k', 'none') FROM pdb_nodes WHERE node_id = $id;";
};
is($node->safe_psql('postgres', "$by_key BEGIN; "
       . join(' ', map { $read->(9451000 + $_) } 1 .. 60) . ' COMMIT;'),
   join("\n", ('none') x 20, 21 .. 60),
   'versions with no properties, emptied and ordinary all read back: none has a zero length');
my %last;
for my $e (journal_entries())
{
    $last{$e->{id}} = $e
        if $e->{id} > 9451000 && $e->{id} <= 9451060 && $e->{off} >= 0
           && ($e->{op} == 4 || $e->{op} == 6);
}
my @recs = sort { $a->{seq} <=> $b->{seq} || $a->{off} <=> $b->{off} } values %last;
cmp_ok(scalar(@recs), '==', 60, 'the journal names a record for each of the sixty versions');
my $path = sub {
    return sprintf("%s/pdb_csr/plexaridb_graph_store_%s_1.blob.%08d",
                   $node->data_dir, $dboid, $_[0]->{seq});
};
my $empty_ok = 1;
for my $r (@recs)
{
    open(my $fh, '<:raw', $path->($r)) or die;
    seek($fh, $r->{off}, 0);
    my $h;
    read($fh, $h, 8) == 8 or die;
    my ($len) = unpack('L', $h);
    $empty_ok = 0 if $len == 0;
    close($fh);
}
ok($empty_ok, 'and on disk every record has bytes, the empty versions included');

# 2. The record of an ordinary version, between two others, zeroed whole.
my @ordinary = grep { $_->{id} > 9451021 && $_->{id} < 9451060 } @recs;
my ($before, $victim, $after) = @ordinary[10, 11, 12];
is($before->{seq}, $after->{seq}, 'the three records are in one log');
{
    open(my $fh, '+<:raw', $path->($victim)) or die;
    seek($fh, $victim->{off}, 0);
    my $h;
    read($fh, $h, 8) == 8 or die;
    my ($len) = unpack('L', $h);
    cmp_ok($len, '>', 0, 'the record had bytes');
    seek($fh, $victim->{off}, 0);
    print $fh ("\0" x (8 + $len));
    close($fh);
}
my $want = sub { return $_[0]->{id} - 9451000; };

# Read first in its transaction: the direct read, no window before it.
my ($rc, $stdout, $stderr) = $node->psql('postgres', "$by_key BEGIN; SAVEPOINT s; "
    . $read->($victim->{id}) . ' ROLLBACK TO s; '
    . $read->($before->{id}) . ' ' . $read->($after->{id}) . ' COMMIT;', on_error_stop => 0);
like($stderr, qr/cannot be read/, 'the zeroed record raises on the direct read');
is($stdout, join("\n", $want->($before), $want->($after)), 'and its neighbours read back whole');

# After its neighbour: through the window the neighbour's read leaves.
($rc, $stdout, $stderr) = $node->psql('postgres', "$by_key BEGIN; "
    . $read->($before->{id}) . ' SAVEPOINT s; ' . $read->($victim->{id})
    . ' ROLLBACK TO s; ' . $read->($after->{id}) . ' COMMIT;', on_error_stop => 0);
like($stderr, qr/cannot be read/, 'the zeroed record raises through a window');
is($stdout, join("\n", $want->($before), $want->($after)), 'and the records around it read back whole');
unlike($stdout, qr/none/, 'no zeroed record is read as a version with no properties');

$node->stop;
done_testing();
