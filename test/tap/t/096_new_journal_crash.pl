# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 096_new_journal_crash.pl — a power cut while a new graph's first commit is
# being flushed loses nothing that was confirmed.
#
# A start cuts the journal back to its durable point, and redo writes the
# committed entries after it again.  A new journal has its point from the
# beginning.  Without it nothing would be cut, and:
#
#   1. a journal file that reached the disk in part, with another begun after
#      it, would be taken for whole: the later file's header says that every
#      change up to it is in the files before;
#   2. half an entry at the journal's end would stay there.  Later commits
#      would be written after it and read back until the next start, which
#      cuts the journal at the half entry and them with it.
#
# A power cut is a stop of every process at once, after which the test takes
# away the end of a file that nothing had flushed.  The second case is a data
# directory as versions up to 0.4.0 could leave it: without a point.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);
use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;

sub new_graph
{
    my ($name) = @_;
    my $node = PostgreSQL::Test::Cluster->new($name);
    $node->init;
    $node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'plexaridb'
autovacuum = off
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
plexaridb.csr_journal_segment_mb = 1
plexaridb.csr_journal_flush_ms = 60000
});
    $node->start;
    $node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
    $node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
    # The store flusher takes over the flushes of a store that has been
    # opened: commits then wait for the write-ahead log alone.
    $node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
    return $node;
}

sub nodes
{
    my ($from, $count, $label) = @_;
    return "INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) "
         . "SELECT $from + g, '$label', ARRAY['$label'], '{}' FROM generate_series(1, $count) g";
}

sub counted
{
    my ($node, $label) = @_;
    return $node->safe_psql('postgres',
        "SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type = '$label') || '|' || "
      . "(SELECT count(*) FROM pdb_cypher('MATCH (n:$label) RETURN n'))");
}

sub file
{
    my ($node, $end) = @_;
    my ($path) = glob($node->data_dir . "/pdb_csr/*.delta.$end");
    return $path;
}

# The journal position the durable point names: file number and entry.  Of its
# two records the one with the higher counter holds.
sub point
{
    my ($node) = @_;
    my $path = file($node, 'durable');
    return 'none' if !defined $path;
    my $data = slurp_file($path);
    my ($best, $at) = (0, 'none');
    for my $from (0, 512)
    {
        next if length($data) < $from + 32;
        my ($counter, $seq, undef, $entry) = unpack('x8 Q< L< L< q<', substr($data, $from));
        ($best, $at) = ($counter, "$seq:$entry") if $counter > $best;
    }
    return $at;
}

sub wait_for
{
    my ($cond, $what) = @_;
    for (1 .. 10 * $PostgreSQL::Test::Utils::timeout_default)
    {
        return 1 if $cond->();
        usleep(100_000);
    }
    diag("timed out: $what");
    return 0;
}

# 1. The first commit fills the first file and is held before its flush; a
# second session's commit fills the second file meanwhile.
{
    my $node = new_graph('firstfile');
    my $gate = $node->background_psql('postgres');
    my $one = $node->background_psql('postgres');
    is(file($node, '00000001'), undef, 'a new graph has no journal');
    # The store flusher has taken the store over within one of its rounds.
    usleep(1_000_000);

    $gate->query_safe("SELECT pg_advisory_lock(x'5044425041555345'::bigint + 11)");
    $one->query_safe("SET plexaridb.debug_store_pause = 'flush'");
    my $pid = $one->query_safe('SELECT pg_backend_pid()');
    $one->query_until(qr/sent/, "\\echo sent\n" . nodes(100_000, 23_000, 'Held') . ";\n");
    ok(wait_for(sub { defined file($node, '00000002') }, 'the roll'),
       'the first commit began a second file and is held before its flush');
    is(point($node), '1:0', 'the journal has its durable point already, at its start');

    $node->safe_psql('postgres', nodes(1, 23_000, 'Confirmed'));
    is(counted($node, 'Confirmed'), '23000|23000', 'another session commits meanwhile');
    ok(defined file($node, '00000003'), 'and begins a third file');
    # Nothing flushed the first two files: only then may a power cut shorten them.
    # This fails on a server so slow that the store flusher had not yet taken
    # the store over, or has made its next flush, a minute after the start.
    is(point($node), '1:0', 'neither of the first two files has been flushed');

    my @pids = split /\n/, $node->safe_psql('postgres',
        'SELECT pid FROM pg_stat_activity WHERE pid <> pg_backend_pid()');
    kill 'STOP', @pids;
    $node->kill9;
    kill 'KILL', @pids;
    # What a power cut may leave of two files that were not flushed: each
    # its header, which is flushed before the file has its name, and some of
    # its entries, the last in part.
    for my $name ('00000001', '00000002')
    {
        my $path = file($node, $name);
        truncate($path, 48 + 48 * 1000 + 24) or die "could not truncate $path: $!";
    }
    $_->{run}->kill_kill for ($gate, $one);
    start_after_crash($node);
    is(counted($node, 'Confirmed'), '23000|23000', 'what was confirmed is there after the power cut');
    is(counted($node, 'Held'), '0|0', 'what was not committed is not');
    $node->safe_psql('postgres', nodes(200_000, 50, 'Later'));
    $node->restart;
    is(counted($node, 'Confirmed') . ' ' . counted($node, 'Later'), '23000|23000 50|50',
       'and after a later commit and a restart');
    $node->stop;
}

# 2. Half an entry at the end of a journal that has no point.
{
    my $node = new_graph('halfentry');
    $node->safe_psql('postgres', nodes(1, 5, 'Before'));
    $node->stop;
    unlink file($node, 'durable') or die "no durable point to remove: $!";
    open(my $f, '>>:raw', file($node, '00000001')) or die $!;
    print $f "\1" x 24;
    close($f);
    $node->start;
    is(counted($node, 'Before'), '5|5', 'the whole entries are read');
    ok(defined file($node, 'durable'), 'the start gave the journal a point');
    $node->safe_psql('postgres', nodes(1_000, 20, 'After'));
    is(counted($node, 'After'), '20|20', 'commits go on');
    $node->restart;
    is(counted($node, 'Before') . ' ' . counted($node, 'After'), '5|5 20|20',
       'and are there after a restart');
    $node->stop('immediate');
    start_after_crash($node);
    is(counted($node, 'Before') . ' ' . counted($node, 'After'), '5|5 20|20', 'and after a crash');
    $node->stop;
}

# 3. Good entries after damage inside such a journal are not cut away.
{
    my $node = new_graph('damaged');
    $node->safe_psql('postgres', nodes(1, 50, 'Whole'));
    $node->stop;
    unlink file($node, 'durable') or die "no durable point to remove: $!";
    my $path = file($node, '00000001');
    my $whole = slurp_file($path);
    my $size = -s $path;
    open(my $f, '+<:raw', $path) or die $!;
    seek($f, 48 + 48 * 10, 0);
    print $f "\1" x 48;
    close($f);
    $node->start;
    is(-s $path, $size, 'nothing is cut away behind the damage');
    $node->stop;
    # Mended, it is read whole.
    open($f, '>:raw', $path) or die $!;
    print $f $whole;
    close($f);
    $node->start;
    is(counted($node, 'Whole'), '50|50', 'mended, it is read whole');
    $node->stop;
}

# 4. Files under names of another form, as a copy made by hand may have, neither
# keep the server from starting nor take the place of the journal's newest file.
# The first file is one the base no longer needs.
{
    my $node = new_graph('strays');
    $node->safe_psql('postgres', nodes(1, 23_000, 'Old'));
    $node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
    $node->safe_psql('postgres', nodes(100_000, 50, 'New'));
    $node->stop;
    unlink file($node, 'durable') or die "no durable point to remove: $!";
    my $first = file($node, '00000001');
    my $second = file($node, '00000002');
    my $size = -s $second;
    (my $low = $first) =~ s/00000001$/1/;
    (my $high = $first) =~ s/00000001$/7/;
    rename($first, $low) or die $!;
    open(my $f, '>:raw', $high) or die $!;
    print $f slurp_file($second);
    close($f);
    open($f, '>>:raw', $second) or die $!;
    print $f "\1" x 24;
    close($f);
    ok($node->start(fail_ok => 1), 'the server starts');
    is(-s $second, $size, "the newest file's unfinished end is cut");
    is(point($node), '2:50', 'and the point is at its end');
    $node->stop;
}

done_testing();
