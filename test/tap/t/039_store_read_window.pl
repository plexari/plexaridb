# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 039_store_read_window.pl — a damaged version record beside good ones.
#
# A backend reads the versions its delta names from the version log.  A
# read that finds nothing cached takes the bytes that follow its record
# too, and the next records come out of that window.  Every record served
# from a window passes its own checksum first; one that does not is read
# again from the file, alone, and refused there as it would have been with
# no window.  So a damaged record costs its own read and no other:
#
#   1. versions written together read back through a window;
#   2. with one byte of a record changed on disk, the record before it and the
#      record after it read back whole in one transaction, and the damaged
#      one raises -- before, between and after reads of its neighbours.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('readwindow');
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

$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 9391000 + g, 'TapWin', ARRAY['TapWin'], jsonb_build_object('k', 0)
      FROM generate_series(1, 60) g;
    SELECT pdb_graph_store_build() IS NOT NULL;
});
$node->safe_psql('postgres', q{
    UPDATE pdb_nodes SET properties = jsonb_build_object('k', node_id - 9391000)
     WHERE node_id BETWEEN 9391001 AND 9391060;
});

my $by_key = 'SET enable_seqscan = off; SET enable_bitmapscan = off;';
my $read = sub {
    my ($id) = @_;
    return "SELECT properties ->> 'k' FROM pdb_nodes WHERE node_id = $id;";
};

# 1. Sixty versions, written by one statement, read by key in one transaction.
my $out = $node->safe_psql('postgres', "$by_key BEGIN; "
    . join(' ', map { $read->(9391000 + $_) } 1 .. 60)
    . " SELECT 'served ' || (blob_window_served > 0) || ' reads ' || (blob_window_reads > 0)"
    . " FROM pdb_delta_read_stats(); COMMIT;");
is($out, join("\n", 1 .. 60, 'served true reads true'),
   'sixty versions read back by key, the ones after the first out of a window');

# 2. Three records in a row in one log; a byte of the middle one changed.
my %last;
for my $e (journal_entries())
{
    $last{$e->{id}} = $e
        if $e->{id} > 9391000 && $e->{id} <= 9391060 && $e->{off} >= 0
           && ($e->{op} == 4 || $e->{op} == 6);
}
my @recs = sort { $a->{seq} <=> $b->{seq} || $a->{off} <=> $b->{off} } values %last;
cmp_ok(scalar(@recs), '==', 60, 'the journal names a record for each of the sixty versions');
my ($before, $victim, $after) = @recs[29, 30, 31];
is($victim->{seq}, $before->{seq}, 'the three records are in one log');
is($after->{seq}, $before->{seq}, 'the three records are in one log (the last)');
cmp_ok($after->{off} - $before->{off}, '<', 8192,
       'and close enough that one window holds them');
{
    my $path = sprintf("%s/pdb_csr/plexaridb_graph_store_%s_1.blob.%08d",
                       $node->data_dir, $dboid, $victim->{seq});
    open(my $fh, '+<:raw', $path) or die "$path: $!";
    seek($fh, $victim->{off}, 0);
    my $h;
    read($fh, $h, 8) == 8 or die "$path: no record at $victim->{off}";
    my ($len) = unpack('L', $h);
    cmp_ok($victim->{off} + 8 + $len, '<=', $after->{off}, 'the record ends before the next begins');
    cmp_ok($len, '>', 0, 'the record has bytes');
    my $b;
    seek($fh, $victim->{off} + 8 + int($len / 2), 0);
    read($fh, $b, 1) == 1 or die "$path: short record at $victim->{off}";
    seek($fh, $victim->{off} + 8 + int($len / 2), 0);
    print $fh (chr(ord($b) ^ 0x5a));
    close($fh);
}

my $want = sub { return $_[0]->{id} - 9391000; };
# The neighbours first, the damaged one between them, in one transaction.
my ($rc, $stdout, $stderr) = $node->psql('postgres', "$by_key BEGIN; "
    . $read->($before->{id}) . ' SAVEPOINT s; ' . $read->($victim->{id})
    . ' ROLLBACK TO s; ' . $read->($after->{id}) . ' COMMIT;', on_error_stop => 0);
is($stdout, join("\n", $want->($before), $want->($after)),
   'the records before and after the damaged one read back whole');
like($stderr, qr/cannot be read/, 'and the damaged one raises');

# The damaged one first: its failed read leaves no window behind it.
($rc, $stdout, $stderr) = $node->psql('postgres', "$by_key BEGIN; SAVEPOINT s; "
    . $read->($victim->{id}) . ' ROLLBACK TO s; '
    . $read->($before->{id}) . ' ' . $read->($after->{id}) . ' COMMIT;', on_error_stop => 0);
is($stdout, join("\n", $want->($before), $want->($after)),
   'read first, the damaged record raises and its neighbours still read back');
like($stderr, qr/cannot be read/, 'the damaged record raises when read first');

# Every other version, in order past the damaged one, then the damaged one.
my @others = grep { $_ != $victim->{id} } map { 9391000 + $_ } 1 .. 60;
($rc, $stdout, $stderr) = $node->psql('postgres', "$by_key BEGIN; "
    . join(' ', map { $read->($_) } @others) . ' ' . $read->($victim->{id}));
is($stdout, join("\n", map { $_ - 9391000 } @others),
   'the other fifty-nine versions read back in one transaction');
like($stderr, qr/cannot be read/, 'and the damaged one raises after them');

$node->stop;
done_testing();
