# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 097_damaged_journal.pl — damage inside the store's journal is reported, and
# never read as the end of the graph's history.
#
# A crash can leave the journal's last entry half written, and that entry was
# never confirmed: it is dropped without a word.  An entry that fails its
# checksum anywhere else was whole once, so the disk lost it.  Here one entry's
# bytes are changed by hand:
#
#   1. with the server down: every read refuses and names the place, a build
#      refuses, and the files stay as they are.  With the entry's bytes back,
#      the whole graph is back;
#   2. while the server runs: what shared memory holds is still read, a build
#      refuses, and a dump taken then holds the whole graph.  When the journal
#      lost its end, its newest file or every file, a write is refused too,
#      since it would hide the loss, and a TRUNCATE is refused only when the
#      newest file is gone;
#   3. after a crash, before the recovery's start: the recovery does not cut
#      the good entries after it away;
#   4. after a crash, in what the recovery replays, its first entries
#      included, and with a build among them: redo writes them again;
#   5. the last entry, which nothing follows: the durable point covers it,
#      after a clean stop and after a crash;
#   6. an unconfirmed half entry at the end of the file is still no damage;
#   7. a file that lost its end, the newest one and an older one, a file whose
#      header does not read, and a file that is gone;
#   8. a backup taken of a server whose journal is damaged, also when its first
#      recovery is cut short; a backup whose copy of the journal lacks only what
#      the WAL holds is whole;
#   9. a standby: the last entry after a clean stop, entries a crash left
#      unflushed, and no false report once the store was dropped and made
#      again, there or in a backup that has the earlier store's durable point.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use File::Basename qw(basename);
use File::Copy qw(copy);
use File::Path qw(rmtree);
use FindBin;
use PostgreSQL::Test::RecursiveCopy;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;

my ($HEADER, $ENTRY) = (48, 48);
my $node = PostgreSQL::Test::Cluster->new('damaged');
$node->init(allows_streaming => 1);
$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'plexaridb'
autovacuum = off
checkpoint_timeout = 1h
wal_level = replica
max_wal_senders = 4
max_locks_per_transaction = 512
plexaridb.csr_journal_segment_mb = 1
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
});
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');

sub add
{
    my ($from, $count) = @_;
    $node->safe_psql('postgres',
        "SELECT pdb_create_node(g, 'D', jsonb_build_object('k', g)) "
      . "FROM generate_series($from, $from + $count - 1) g");
}

# The nodes as SQL and as Cypher read them.
sub counted
{
    return $node->safe_psql('postgres',
        "SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type = 'D') || '|' || "
      . "(SELECT count(*) FROM pdb_cypher('MATCH (n:D) WHERE n.k > 0 RETURN n.k'))");
}

sub journals
{
    my ($server) = @_;
    my @files = sort glob(($server // $node)->data_dir . '/pdb_csr/*.delta.[0-9]*');
    return @files;
}

sub journal { return (journals(@_))[-1]; }

sub entries { return ((-s journal(@_)) - $HEADER) / $ENTRY; }

# Waits until the background flush has covered every entry: the newest of the
# durable point's two records names the entry count.
sub wait_flushed
{
    my ($want) = (entries());
    my ($file) = glob($node->data_dir . '/pdb_csr/*.delta.durable');
    for (1 .. 300)
    {
        my $newest = [ 0, 0 ];
        open(my $fh, '<:raw', $file) or die "$file: $!";
        for my $at (0, 512)
        {
            sysseek($fh, $at, 0);
            next unless (sysread($fh, my $rec, 48) // 0) == 48;
            my @f = unpack('VVQVVqQ', $rec);
            $newest = [ $f[2], $f[5] ] if $f[2] > $newest->[0];
        }
        close($fh);
        return 1 if $newest->[1] == $want;
        select(undef, undef, undef, 0.1);
    }
    die "the journal's $want entries were not flushed";
}

# The store's files of a stopped server, kept and put back.
sub keep_files
{
    my $kept = $node->basedir . '/kept';
    rmtree($kept);
    PostgreSQL::Test::RecursiveCopy::copypath($node->data_dir . '/pdb_csr', $kept);
}

sub put_back
{
    rmtree($node->data_dir . '/pdb_csr');
    PostgreSQL::Test::RecursiveCopy::copypath($node->basedir . '/kept',
        $node->data_dir . '/pdb_csr');
}

sub shorten
{
    my ($file, $count) = @_;
    truncate($file, (-s $file) - $count * $ENTRY) or die "$file: $!";
}

# No read and no build: no part of the graph is taken for the whole.
sub all_refused
{
    my ($name, $why) = @_;
    for my $sql ('SELECT count(*) FROM pdb_nodes', 'SELECT pdb_graph_store_build()',
        'SELECT count(*) FROM pdb_nodes')
    {
        my ($rc, $out, $err) = $node->psql('postgres', $sql);
        isnt($rc, 0, "$name: $sql is refused");
        like($err, $why, "$name: and says why");
    }
}

# Changes one byte of an entry; done twice, the entry is as it was.
sub flip
{
    my ($entry, $server) = @_;
    open(my $fh, '+<:raw', journal($server)) or die "journal: $!";
    sysseek($fh, $HEADER + $entry * $ENTRY + 8, 0) or die $!;
    sysread($fh, my $byte, 1) == 1 or die 'no such entry';
    sysseek($fh, $HEADER + $entry * $ENTRY + 8, 0) or die $!;
    syswrite($fh, chr(ord($byte) ^ 0x5A), 1) == 1 or die $!;
    close($fh);
}

sub refuses
{
    my ($sql, $message, $entry, $name) = @_;
    my ($rc, $out, $err) = $node->psql('postgres', $sql);
    isnt($rc, 0, "$name is refused");
    like($err, qr/\Q$message\E.*entry $entry of .*fails its checksum/s, "$name names the damage");
}

my $READ = 'the graph cannot be read: its journal is damaged';
# What the store flusher says, when it looks before the first read does.
my $FLUSHER = 'no longer holds all that had been saved';
my $BUILD = 'the graph store cannot be built: its journal is damaged';

# 1. With the server down.
add(1, 20);
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
add(101, 50);
is(counted(), '70|70', 'the whole graph is there');
my $bad = entries() - 40;
$node->stop('fast');
my $size = -s journal();
flip($bad);
$node->start;
refuses("SELECT count(*) FROM pdb_nodes", $READ, $bad, 'a read in SQL');
refuses("SELECT * FROM pdb_cypher('MATCH (n:D) WHERE n.k > 0 RETURN n.k')", $READ, $bad,
    'a read in Cypher');
refuses('SELECT pdb_graph_store_build()', $BUILD, $bad, 'a build');
refuses('SELECT pdb_graph_store_rebuild()', $BUILD, $bad, 'a rebuild');
$node->stop('fast');
is(-s journal(), $size, 'the journal file is as long as before');
flip($bad);
$node->start;
is(counted(), '70|70', 'with the bytes back, the whole graph is back');

# 2. While the server runs.
flip($bad);
is(counted(), '70|70', 'what shared memory holds is still read');
refuses('SELECT pdb_graph_store_build()', $BUILD, $bad, 'a build beside good memory');
is(counted(), '70|70', 'and after the refused build');
my $dump = $node->basedir . '/graph.dump';
$node->command_ok([ 'pg_dump', '-Fc', '-f', $dump, $node->connstr('postgres') ],
    'a dump is taken');
$node->safe_psql('postgres', 'CREATE DATABASE restored');
$node->command_ok([ 'pg_restore', '-d', $node->connstr('restored'), $dump ], 'and restored');
is($node->safe_psql('restored', 'SELECT count(*) FROM plexaridb.pdb_nodes'), '70',
    'the dump holds the whole graph');
$node->safe_psql('postgres', 'DROP DATABASE restored');
flip($bad);

# The journal's end lost while the server runs, for a session that wrote
# before and has the file open, and for a new one.
my $WRITE = 'the graph cannot be changed: its journal is damaged';
my $ADD = "SELECT pdb_create_node(999, 'D', '{\"k\": 999}')";
my $writer = $node->background_psql('postgres', on_error_stop => 0);
$writer->query_safe("SELECT pdb_create_node(151, 'D', '{\"k\": 151}')");
my $file = journal();
my $whole = slurp_file($file);
my ($rc, $out, $err);

sub loss_is_kept
{
    my ($name, $build_says, $nodes) = @_;
    my ($rc, $out, $err) = $node->psql('postgres', $ADD);
    isnt($rc, 0, "$name: a write is refused");
    like($err, qr/\Q$WRITE\E/, "$name: and says why");
    $writer->query($ADD);
    like($writer->{stderr}, qr/\Q$WRITE\E/, "$name: also in a session that wrote before");
    $writer->{stderr} = '';
    ($rc, $out, $err) = $node->psql('postgres', 'SELECT pdb_graph_store_build()');
    isnt($rc, 0, "$name: a build is refused");
    like($err, $build_says, "$name: and says why");
    unlike($err, qr/\Q${\$node->data_dir}\E/, "$name: without the data directory's path");
    is(counted(), "$nodes|$nodes", "$name: what shared memory holds is still read");
}

# Two commits that publish together, each told of the damage: the one that
# writes for both, and the one that only joined it.
sub group_is_told
{
    my $key = "x'504442434C41494D'::bigint";
    my $holder = $node->background_psql('postgres');
    $holder->query_safe("SELECT pg_advisory_lock($key)");
    my @pair;
    for my $n (1, 2)
    {
        my $s = $node->background_psql('postgres', on_error_stop => 0);
        my $pid = $s->query_safe('SELECT pg_backend_pid()');
        $s->query_safe("SET plexaridb.debug_claim_path = 'group_hold'");
        $s->query_until(qr/go/, "\\echo go\nSELECT pdb_create_node(99$n, 'D', '{}');\n\\echo ended\n");
        $node->poll_query_until('postgres',
            "SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $pid")
          or die 'a commit never reached its hold';
        push @pair, $s;
    }
    $holder->query_safe("SELECT pg_advisory_unlock($key)");
    for my $s (@pair)
    {
        $s->query('SELECT 1');
        like($s->{stderr}, qr/\Q$WRITE\E/, 'commits that publish together: each is told');
        $s->{stderr} = '';
        $s->quit;
    }
    $holder->quit;
}

sub put_file_back
{
    open(my $out, '>:raw', $file) or die "$file: $!";
    print $out $whole;
    close($out) or die $!;
}

shorten($file, 5);
loss_is_kept('the end lost at run time', qr/\Q$BUILD\E.*short of what had been saved/s, 71);
group_is_told();
$node->restart;
all_refused('and after a restart', qr/short of what had been saved|$FLUSHER/);
($rc, $out, $err) = $node->psql('postgres', $ADD);
isnt($rc, 0, 'and a write');
$node->stop('fast');
put_file_back();
unlink(glob($node->data_dir . '/pdb_csr/*.broken'));
$node->start;
is(counted(), '71|71', 'with the end back, the whole graph is back');

$writer = $node->background_psql('postgres', on_error_stop => 0);
$writer->query_safe("SELECT pdb_create_node(152, 'D', '{\"k\": 152}')");
$whole = slurp_file($file);
unlink($file) or die $!;
loss_is_kept('every file lost at run time', qr/segment 1 .* is missing.*ERROR/s, 72);
ok(!-e $file, 'and no new file took its place');
($rc, $out, $err) = $node->psql('postgres', 'TRUNCATE pdb_nodes');
isnt($rc, 0, 'a TRUNCATE is refused, which a standby would pass over');
put_file_back();
$node->safe_psql('postgres', 'DELETE FROM pdb_nodes WHERE node_id IN (151, 152)');
is(counted(), '70|70', 'with the file back, the store takes writes');
$writer->quit;
$bad = entries() - 10;

# 3. After a crash, in what a checkpoint has passed.
$node->safe_psql('postgres', 'CHECKPOINT');
add(201, 5);
$node->stop('immediate');
flip($bad);
start_after_crash($node);
refuses("SELECT count(*) FROM pdb_nodes", $READ, $bad, 'a read after the recovery');
like(slurp_file($node->logfile), qr/CSR journal file .* is damaged at entry $bad/,
    'the recovery logged the damage');
$node->stop('fast');
flip($bad);
$node->start;
is(counted(), '75|75', 'the recovery kept the entries after it, and wrote the newest');

# 4. After a crash, in what the recovery replays.  Flushed first: the start
# cuts entries that were not, before the recovery looks.
$node->safe_psql('postgres', 'CHECKPOINT');
add(301, 20);
$bad = entries() - 8;
wait_flushed();
$node->stop('immediate');
flip($bad);
start_after_crash($node);
is(counted(), '95|95', 'redo wrote the damaged entry and the ones after it again');

$node->safe_psql('postgres', 'CHECKPOINT');
$bad = entries();
add(401, 20);
wait_flushed();
$node->stop('immediate');
flip($bad + $_) for (0 .. 2);
start_after_crash($node);
is(counted(), '115|115', 'redo wrote the first entries after the checkpoint again');
like(slurp_file($node->logfile), qr/3 damaged entries from entry $bad on are written again/,
    'and logged it');

# The end of the file lost, all of it after the checkpoint, and a build among
# the lost entries, whose record redo passes on its way.
$node->safe_psql('postgres', 'CHECKPOINT');
add(421, 10);
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
add(431, 10);
wait_flushed();
$node->stop('immediate');
shorten(journal(), 20);
start_after_crash($node);
is(counted(), '135|135', 'redo wrote the lost end again, past a build');
ok(!glob($node->data_dir . '/pdb_csr/*.broken'), 'and the journal is whole');

# A damaged run that starts one entry before what the recovery replays: nothing
# is cut.
$node->safe_psql('postgres', 'CHECKPOINT');
$bad = entries() - 1;
add(501, 20);
wait_flushed();
$node->stop('immediate');
flip($bad + $_) for (0 .. 2);
start_after_crash($node);
refuses("SELECT count(*) FROM pdb_nodes", $READ, $bad, 'a read after a loss partly in the WAL');
$node->stop('fast');
flip($bad + $_) for (0 .. 2);
$node->start;
is(counted(), '155|155', 'the recovery left the file whole');

# 5. The last entry.
$bad = entries() - 1;
$node->stop('fast');
flip($bad);
$node->start;
refuses("SELECT count(*) FROM pdb_nodes", $READ, $bad, 'a read with the last entry damaged');
$node->stop('fast');
flip($bad);
$node->start;
$node->safe_psql('postgres', 'CHECKPOINT');
wait_flushed();
$node->stop('immediate');
keep_files();
flip($bad);
start_after_crash($node);
all_refused('the last entry damaged, then a crash', qr/lost saved entries from entry $bad on/);
$node->stop('fast');
put_back();

# 6. Half an entry at the end, as a crash leaves it.
open(my $fh, '>>:raw', journal()) or die $!;
syswrite($fh, "\x7F" x 20) == 20 or die $!;
close($fh);
$node->start;
is(counted(), '155|155', 'an unfinished end is no damage');
is($node->safe_psql('postgres', 'SELECT pdb_graph_store_build()'), 't', 'and the store builds');
is(counted(), '155|155', 'with the whole graph');

# 7. Files that lost their end, or their header.
add(601, 10);
$node->stop('fast');
keep_files();
shorten(journal(), 5);
$node->start;
all_refused('the newest file shortened', qr/short of what had been saved|$FLUSHER/);
$node->stop('fast');
put_back();
$node->start;
add(1000, 25_000);
add(29_001, 10);                # the second file's: a transaction's entries share one
is(counted(), '25175|25175', 'the journal rolled');
$file = journal();
$whole = slurp_file($file);
unlink($file) or die $!;
for my $sql ($ADD, 'SELECT pdb_graph_store_build()', 'TRUNCATE pdb_nodes')
{
    ($rc, $out, $err) = $node->psql('postgres', $sql);
    isnt($rc, 0, "the newest file lost at run time: $sql is refused");
    like($err, qr/its journal is damaged/, 'and says why');
}
put_file_back();
$node->stop('fast');
is(scalar(my @two = journals()), 2, 'into a second file');
keep_files();
shorten((journals())[0], 100);
$node->start;
all_refused('an older file shortened', qr/short of what had been saved|$FLUSHER/);
$node->stop('fast');
put_back();
open($fh, '+<:raw', journal()) or die $!;
syswrite($fh, 'XXXX') == 4 or die $!;
close($fh);
$node->start;
all_refused('a damaged header', qr/the header of .* does not read|$FLUSHER/);
$node->stop('fast');
put_back();
unlink(journal()) or die $!;
$node->start;
all_refused('the newest file gone', qr/short of what had been saved|$FLUSHER/);
$node->stop('fast');
put_back();
unlink(journals()) == 2 or die $!;
$node->start;
all_refused('every file gone', qr/every journal file of graph 1 is gone|$FLUSHER/);
$node->stop('fast');
put_back();
$node->start;
$node->safe_psql('postgres', 'CHECKPOINT');
$node->stop('immediate');
keep_files();
unlink(journal()) or die $!;
start_after_crash($node);
all_refused('the newest file gone, then a crash', qr/is gone|$FLUSHER/);
for my $round ('after the recovery', 'after one more crash', 'after a clean restart')
{
    for my $sql ($ADD, 'TRUNCATE pdb_nodes')
    {
        ($rc, $out, $err) = $node->psql('postgres', $sql);
        isnt($rc, 0, "$round: $sql is refused");
        like($err, $sql =~ /TRUNCATE/ ? qr/\Q$WRITE\E/ : qr/is gone|$FLUSHER/, 'and says why');
    }
    last if $round =~ /clean/;
    if ($round =~ /recovery/)
    {
        $node->stop('immediate');
        start_after_crash($node);
    }
    else
    {
        $node->restart;
    }
}
$node->stop('fast');
put_back();
unlink((journals())[0]) or die $!;
$node->start;
all_refused('an older file gone', qr/its journal is damaged.*is gone|$FLUSHER/s);
$node->stop('fast');
put_back();
$node->start;
is(counted(), '25175|25175', 'with the files back, the whole graph is back');

# 8. A backup of a server that still has in memory what its journal lost.
$node->safe_psql('postgres', 'CHECKPOINT');
wait_flushed();
my $good = slurp_file(journal());
shorten(journal(), 5);
is(counted(), '25175|25175', 'the server reads the graph from memory');
$node->backup('damaged_backup');
open($fh, '>:raw', journal()) or die $!;
print $fh $good;
close($fh);
my $restored = PostgreSQL::Test::Cluster->new('restored');
$restored->init_from_backup($node, 'damaged_backup');
$restored->start;
for my $sql ('SELECT count(*) FROM pdb_nodes', 'SELECT pdb_graph_store_build()')
{
    my ($rc, $out, $err) = $restored->psql('postgres', $sql);
    isnt($rc, 0, "the restored backup: $sql is refused");
}
$restored->stop;

# A backup begun before 10 of the journal's entries, whose first recovery stops
# while it waits for the WAL file that holds the last 5 of them.
my $held = $node->backup_dir . '/held';
my $archive = $node->basedir . '/held_wal';
mkdir $archive or die $!;
my $holder = $node->background_psql('postgres');
$holder->query_safe("SELECT pg_backup_start('held', true)");
add(29_101, 5);
$node->safe_psql('postgres', 'SELECT pg_switch_wal()');
add(29_111, 5);
wait_flushed();
PostgreSQL::Test::RecursiveCopy::copypath($node->data_dir, $held,
    filterfn => sub { return $_[0] !~ m{^(postmaster\.pid|postmaster\.opts|pg_wal/.+)$}; });
my $label = $holder->query_safe('SELECT labelfile FROM pg_backup_stop(false)');
$holder->quit;
append_to_file("$held/backup_label", "$label\n");
my ($first_wal) = $label =~ /\(file ([0-9A-F]{24})\)/ or die "no file in: $label";
my @wal = grep { m{/[0-9A-F]{24}$} } glob($node->data_dir . '/pg_wal/*');
for my $case ([ 'lacks_wal_only', 10 ], [ 'lacks_more', 20 ])
{
    my ($name, $short) = @$case;
    my $cut = PostgreSQL::Test::Cluster->new($name);
    $cut->init_from_backup($node, 'held');
    $cut->append_conf('postgresql.conf', "restore_command = 'cp $archive/%f %p'");
    $cut->set_standby_mode;
    shorten(journal($cut), $short);
    unlink glob("$archive/*");
    copy($node->data_dir . "/pg_wal/$first_wal", $archive) or die $!;
    system_or_bail('pg_ctl', '-W', '-D', $cut->data_dir, '-l', $cut->logfile, 'start');
    my $point = $cut->data_dir . '/pdb_csr/*.durable.redo';
    for (1 .. 300) { last if glob($point); select(undef, undef, undef, 0.1); }
    my @kept = glob($point);
    ok(scalar(@kept), "$name: the recovery keeps the backup's durable point");
    system_or_bail('pg_ctl', '-m', 'immediate', '-D', $cut->data_dir, 'stop');
    for my $file (@wal) { copy($file, $archive) or die $!; }
    start_after_crash($cut);
    my ($rc, $out, $err) = $cut->psql('postgres', 'SELECT count(*) FROM pdb_nodes');
    if ($short == 10) { is($out, '25185', "$name: the WAL filled the journal"); }
    else { isnt($rc, 0, "$name: a read is refused"); }
    # Lost for good, the point says so until a TRUNCATE or a promotion.
    @kept = glob($point);
    is(scalar(@kept), $short == 10 ? 0 : 1, "$name: and the point is settled, or kept");
    $cut->stop;
}

# 9. A standby, whose redo flushes the journal only at a restartpoint here.
sub standby
{
    my ($name) = @_;
    $node->backup($name);
    my $standby = PostgreSQL::Test::Cluster->new($name);
    $standby->init_from_backup($node, $name, has_streaming => 1);
    $standby->append_conf('postgresql.conf', q{
plexaridb.csr_redo_flush_ms = 600000
plexaridb.csr_redo_flush_records = 1000000
});
    $standby->start;
    return $standby;
}

sub on_standby
{
    my ($standby) = @_;
    $node->wait_for_replay_catchup($standby);
    return $standby->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes');
}

my $standby = standby('standby_crash');
add(30_001, 5);
$node->safe_psql('postgres', 'CHECKPOINT');
on_standby($standby);
$standby->safe_psql('postgres', 'CHECKPOINT');
$bad = entries($standby);
add(30_101, 25);
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
add(30_126, 25);
is(on_standby($standby), '25240', 'the standby has the whole graph');
$standby->stop('immediate');
flip($bad + $_, $standby) for (0 .. 39);
start_after_crash($standby);
is(on_standby($standby), '25240', 'its redo wrote the first unflushed entries again, past a build');

$node->safe_psql('postgres', 'CHECKPOINT');
on_standby($standby);
$standby->safe_psql('postgres', 'CHECKPOINT');
$standby->stop('fast');
$bad = entries($standby) - 1;
flip($bad, $standby);
$standby->start;
($rc, $out, $err) = $standby->psql('postgres', 'SELECT count(*) FROM pdb_nodes');
isnt($rc, 0, 'its last entry damaged: a read is refused');
like($err, qr/entry $bad of .*fails its checksum.*fresh base backup/s, 'and says what to do');
add(30_201, 5);
$node->wait_for_replay_catchup($standby);
($rc, $out, $err) = $standby->psql('postgres', 'SELECT count(*) FROM pdb_nodes');
isnt($rc, 0, 'and still refused once the primary wrote more');
$standby->stop('fast');

$standby = standby('standby_again');
my ($point_file) = glob($node->data_dir . '/pdb_csr/*.delta.durable');
my $old_point = slurp_file($point_file);
$node->safe_psql('postgres', 'DROP EXTENSION plexaridb CASCADE');
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
add(1, 7);
is(on_standby($standby), '7', 'the standby has the store made again');
$standby->restart;
is(on_standby($standby), '7', 'and after a clean restart');
$standby->stop('immediate');
start_after_crash($standby);
is(on_standby($standby), '7', 'and after a crash');
$standby->stop;

# A standby that has replayed no write since it was made.
$standby = standby('standby_quiet');
$standby->stop('fast');
shorten(journal($standby), 3);
$standby->start;
($rc, $out, $err) = $standby->psql('postgres', 'SELECT count(*) FROM pdb_nodes');
isnt($rc, 0, 'a quiet standby that lost the end of its journal: a read is refused');
$standby->stop('fast');

# One that lost its only file, and the TRUNCATE after which it needs it no more.
unlink(journals($standby)) == 1 or die 'the standby has more than one journal file';
$standby->start;
($rc, $out, $err) = $standby->psql('postgres', 'SELECT count(*) FROM pdb_nodes');
isnt($rc, 0, 'a standby that lost its only journal file: a read is refused');
my $ids = "SELECT string_agg(node_id::text, ' ' ORDER BY node_id) FROM pdb_nodes";
add(8, 2);
$node->wait_for_replay_catchup($standby);
($rc, $out, $err) = $standby->psql('postgres', $ids);
isnt($rc, 0, 'and still refused once the primary wrote more');
$node->safe_psql('postgres', 'TRUNCATE pdb_nodes');
add(801, 9);
$node->wait_for_replay_catchup($standby);
is($standby->safe_psql('postgres', $ids), $node->safe_psql('postgres', $ids),
    'after a TRUNCATE it has the nodes the primary has');
my @left = glob($standby->data_dir . '/pdb_csr/*.{broken,redo}');
is(scalar(@left), 0, 'and nothing left that speaks of the loss');
$standby->restart;
is($standby->safe_psql('postgres', $ids), $node->safe_psql('postgres', $ids),
    'and after a restart');
$standby->stop;

$node->backup('mixed');

# What a TRUNCATE takes away can have been damaged: at run time, and where the
# journal is marked broken.
shorten(journal(), 2);
$node->safe_psql('postgres', 'TRUNCATE pdb_nodes');
add(901, 3);
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '3',
    'a TRUNCATE ends a loss at the end of the newest file');
$node->stop('fast');
shorten(journal(), 2);
$node->start;
($rc, $out, $err) = $node->psql('postgres', 'SELECT count(*) FROM pdb_nodes');
isnt($rc, 0, 'a read after the same loss with the server down is refused');
$node->safe_psql('postgres', 'TRUNCATE pdb_nodes');
add(901, 4);
$node->restart;
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '4', 'until a TRUNCATE');

# A crash right after it, with the lost entries still in the WAL that the
# recovery replays: none of them comes back.
for my $case ([ 'its last entries', sub { shorten($_[0], 2) } ],
    [ 'every entry', sub { truncate($_[0], $HEADER) or die $! } ])
{
    my ($lost, $damage) = @$case;
    $node->safe_psql('postgres', 'CHECKPOINT');
    add(911, 5);
    $damage->(journal());
    $node->safe_psql('postgres', 'TRUNCATE pdb_nodes');
    add(921, 2);
    $node->stop('immediate');
    start_after_crash($node);
    is($node->safe_psql('postgres', $ids), '921 922',
        "a file that lost $lost, a TRUNCATE and a crash: only what was added since is there");
}

open($fh, '>:raw', $node->backup_dir . '/mixed/pdb_csr/' . basename($point_file)) or die $!;
print $fh $old_point;
close($fh);
my $mixed = PostgreSQL::Test::Cluster->new('mixed');
$mixed->init_from_backup($node, 'mixed');
$mixed->start;
is($mixed->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '9',
    'a backup with the earlier store\'s point has the store made again');
$mixed->stop;
$node->stop;

# A journal of one file, as every small graph has, and the file gone.
{
    my $small = PostgreSQL::Test::Cluster->new('small');
    $small->init(allows_streaming => 1);
    $small->append_conf('postgresql.conf', $_) for (
        "shared_preload_libraries = 'plexaridb'", 'autovacuum = off', 'checkpoint_timeout = 1h',
        'max_locks_per_transaction = 512', 'plexaridb.csr_janitor_enabled = off');
    $small->start;
    $small->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
    $small->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
    my $nodes = sub { return "SELECT count(pdb_create_node(g, 'D', '{}')) "
          . "FROM generate_series($_[0], $_[1]) g"; };
    $small->safe_psql('postgres', $nodes->(1, 20));
    $small->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
    $small->safe_psql('postgres', $nodes->(21, 90));
    $small->restart;            # the point names the whole journal

    # A standby that has a point of its own, as one made from an old primary
    # does, and loses every file before the primary's TRUNCATE reaches it.
    $small->backup('small');
    my $behind = PostgreSQL::Test::Cluster->new('behind');
    $behind->init_from_backup($small, 'small', has_streaming => 1);
    $behind->start;
    $small->wait_for_replay_catchup($behind);
    $behind->stop('fast');
    my ($old_point) = glob($small->data_dir . '/pdb_csr/*.delta.durable');
    copy($old_point, $behind->data_dir . '/pdb_csr/') or die $!;
    unlink(glob($behind->data_dir . '/pdb_csr/*.delta.flushed'));
    unlink(journals($behind)) or die $!;
    for (1 .. 2)
    {
        $behind->start;
        ($rc, $out, $err) = $behind->psql('postgres', 'SELECT count(*) FROM pdb_nodes');
        isnt($rc, 0, 'a standby without its only file, and with a point: a read is refused');
        $behind->stop('fast');
    }
    $behind->start;

    # The primary's own, lost at a crash.
    $small->safe_psql('postgres', 'CHECKPOINT');
    my $only = journal($small);
    $small->stop('immediate');
    copy($only, $small->basedir . '/only') or die $!;
    unlink($only) or die $!;
    start_after_crash($small);
    for my $sql ('SELECT count(*) FROM pdb_nodes', $nodes->(101, 101), 'TRUNCATE pdb_nodes')
    {
        ($rc, $out, $err) = $small->psql('postgres', $sql);
        isnt($rc, 0, "the only file gone, then a crash: $sql is refused");
        like($err, qr/is gone|$FLUSHER|\Q$WRITE\E/, 'and says why');
    }
    $small->stop('fast');
    copy($small->basedir . '/only', $only) or die $!;
    chmod(0600, $only);
    unlink(glob($small->data_dir . '/pdb_csr/*.broken'));
    $small->start;
    is($small->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '90',
        'the refused TRUNCATE took nothing: with the file back, so is the graph');

    $small->safe_psql('postgres', 'TRUNCATE pdb_nodes');
    $small->safe_psql('postgres', $nodes->(201, 209));
    $small->wait_for_replay_catchup($behind);
    is($behind->safe_psql('postgres', $ids), $small->safe_psql('postgres', $ids),
        'the standby without its only file is whole again after the TRUNCATE');
    $behind->restart;
    is($behind->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '9',
        'and after a restart');
    $_->stop for ($behind, $small);
}

# A server that stops in the middle of a TRUNCATE of a damaged graph: the
# recovery finishes it, and the graph is not refused any more.
{
    my $cut = PostgreSQL::Test::Cluster->new('cut');
    $cut->init;
    $cut->append_conf('postgresql.conf', $_) for (
        "shared_preload_libraries = 'plexaridb'", 'autovacuum = off', 'checkpoint_timeout = 1h',
        'max_locks_per_transaction = 512', 'plexaridb.csr_janitor_enabled = off');
    $cut->start;
    $cut->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
    $cut->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
    $cut->safe_psql('postgres',
        "SELECT count(pdb_create_node(g, 'D', '{}')) FROM generate_series(1, 30) g");
    $cut->restart;
    $cut->safe_psql('postgres', 'CHECKPOINT');
    $cut->stop('immediate');
    shorten(journal($cut), 2);
    start_after_crash($cut);
    ($rc, $out, $err) = $cut->psql('postgres', 'SELECT count(*) FROM pdb_nodes');
    isnt($rc, 0, 'a read of a small graph that lost its end is refused');
    my ($marker) = glob($cut->data_dir . '/pdb_csr/*.broken');
    ok(defined $marker, 'and marks the journal broken');

    my $holder = $cut->background_psql('postgres');
    my $truncate = $cut->background_psql('postgres', on_error_stop => 0);
    $holder->query_safe("SELECT pg_advisory_lock(x'5044425041555345'::bigint + 4)");
    my $pid = $truncate->query_safe('SELECT pg_backend_pid()');
    $truncate->query_safe("SET plexaridb.debug_store_pause = 'truncate'");
    $truncate->query_until(qr/go/, "\\echo go\nTRUNCATE pdb_nodes;\n");
    $cut->poll_query_until('postgres',
        "SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $pid")
      or die 'the TRUNCATE never reached its pause';
    ok(-e $marker, 'the TRUNCATE has not come to the marker');
    $cut->stop('immediate');
    eval { $_->quit } for ($truncate, $holder);
    start_after_crash($cut);
    is($cut->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '0',
        'after the recovery the graph is empty, and read');
    $cut->safe_psql('postgres',
        "SELECT count(pdb_create_node(g, 'D', '{}')) FROM generate_series(101, 104) g");
    $cut->stop('immediate');
    start_after_crash($cut);
    is($cut->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '4',
        'and takes changes, which a crash keeps');
    $cut->stop;
}

# A journal file with changes of transactions the server does not know, as one
# copied from a later moment than the rest: they are cut off.  A crash right
# after that, with the disk losing the end of what was kept: the changes made
# since must not be taken for the lost ones.
{
    my $settings = join("\n", "shared_preload_libraries = 'plexaridb'", 'autovacuum = off',
        'checkpoint_timeout = 1h', 'max_locks_per_transaction = 512',
        'plexaridb.csr_janitor_enabled = off', '');
    my $nodes = sub { return "SELECT count(pdb_create_node(g, 'D', '{}')) "
          . "FROM generate_series($_[0], $_[1]) g"; };
    my $later = PostgreSQL::Test::Cluster->new('later');
    $later->init(allows_streaming => 1);
    $later->append_conf('postgresql.conf', $settings);
    $later->start;
    $later->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
    $later->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
    $later->safe_psql('postgres', $nodes->(1, 20));
    $later->backup('earlier');
    $later->safe_psql('postgres', $nodes->(20 + $_, 20 + $_)) for (1 .. 9);
    $later->stop('fast');

    my $earlier = PostgreSQL::Test::Cluster->new('earlier');
    $earlier->init_from_backup($later, 'earlier');
    $earlier->start;
    is($earlier->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '20',
        'the restored server has the nodes of its backup');
    $earlier->stop('fast');
    copy($_, $earlier->data_dir . '/pdb_csr/') or die $!
      for (journal($later), glob($later->data_dir . '/pdb_csr/*.{durable,blob.*}'));
    is(entries($earlier), 29, 'and is given a journal of a later moment');
    $earlier->start;
    # Held, as a slow disk holds it, so that the point stays as the cut wrote it.
    my $flusher = $earlier->safe_psql('postgres',
        "SELECT pid FROM pg_stat_activity WHERE backend_type LIKE '%flusher%'");
    like($flusher, qr/^\d+$/, 'the background flush is found');
    kill('STOP', $flusher) == 1 or die $!;
    is($earlier->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '20',
        'of which the later changes are cut off');
    is(entries($earlier), 20, 'in the file too');

    # Changes whose WAL is on disk, and the crash before the journal's own
    # flush had moved the point: it is put back as the cut wrote it.
    my ($point) = glob($earlier->data_dir . '/pdb_csr/*.delta.durable');
    copy($point, $earlier->basedir . '/point') or die $!;
    $earlier->safe_psql('postgres', $nodes->(101, 105));
    $earlier->stop('immediate');
    copy($earlier->basedir . '/point', $point) or die $!;
    shorten(journal($earlier), entries($earlier) - 17);
    start_after_crash($earlier);
    ($rc, $out, $err) = $earlier->psql('postgres', 'SELECT count(*) FROM pdb_nodes');
    isnt($rc, 0, 'with three of the kept changes lost, a read is refused');
    unlike($out, qr/\d/, 'and nothing is shown');
    $earlier->stop;
}

done_testing();
