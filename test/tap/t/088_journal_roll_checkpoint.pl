# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 088_journal_roll_checkpoint.pl — a checkpoint waits for a commit that has
# rolled the journal and not yet flushed it.
#
# A start cuts the journal back to its durable point, and redo makes the
# later segments again from their roll records.  A checkpoint between a roll
# and the durable point's move past it puts the record behind the place redo
# starts from; with a second roll after it, a crash would lose the first of
# the two segments and leave a journal no scan can cross.
#
# The store flusher, while it runs, holds every checkpoint itself.  Here the
# server has no room for a background worker, so it never starts and each
# commit flushes for itself.  Two sessions are held between their roll and
# their flush (plexaridb.debug_store_pause = 'flush'):
#
#   1. a checkpoint waits while they are held, and after a crash in that
#      state the graph reads, with every commit from before;
#   2. let go, they commit and the checkpoint completes.
#
# A commit of a few rows is published through its slot's group and a larger one
# by itself, so the crash is tried with each.  A TRUNCATE of the graph starts a
# segment too, and a checkpoint waits for its flush as well (3).

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);
use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;

my $node = PostgreSQL::Test::Cluster->new('rollckpt');
$node->init;
$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'plexaridb'
max_worker_processes = 0
log_checkpoints = on
autovacuum = off
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
plexaridb.csr_journal_segment_mb = 1
});
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(g, 'Keep', jsonb_build_object('k', g)) FROM generate_series(1, 40) g;
});
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$node->safe_psql('postgres', q{
    SELECT pdb_create_edge(g, g + 1, 'keep') FROM generate_series(1, 10) g;
});
$node->safe_psql('postgres', 'CHECKPOINT');
is($node->safe_psql('postgres',
       "SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'plexaridb store flusher'"),
   '0', 'the store flusher is not running');

my $kept = q{
    SELECT (SELECT count(*) FROM pdb_edges WHERE edge_type = 'keep') || '|' ||
           (SELECT count(*) FROM pdb_nodes WHERE node_type = 'Keep') || '|' ||
           (SELECT count(*) FROM pdb_cypher('MATCH (a)-[r:keep]->(b) RETURN r'))};
is($node->safe_psql('postgres', $kept), '10|40|10', 'the graph before');

# The numbers of the journal's segments, the active one last.
sub segments
{
    return map { /\.(\d+)$/ ? $1 + 0 : () }
        sort glob($node->data_dir . '/pdb_csr/*.delta.[0-9]*');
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

# Whether a session has printed the word, taking in what it sent meanwhile.
sub said
{
    my ($session, $word) = @_;
    $session->{run}->pump_nb;
    return $session->{stdout} =~ /\Q$word\E/;
}

# The statement that inserts nodes numbered on from an SQL expression.
sub nodes
{
    my ($from, $count, $label) = @_;
    return "INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) "
         . "SELECT $from + g, '$label', ARRAY['$label'], '{}' FROM generate_series(1, $count) g";
}

my @writers;     # the process ids of the two sessions held last

# Two sessions, each held in a commit that rolled the journal, between the roll
# and the flush; the first one's roll, a checkpoint, the second's roll.  The
# commit is one of 23,000 nodes, past the 1 MB segment by itself, or with $small
# one of ten nodes, the first to pass it after 20,000 nodes that do not.
sub hold_two_rolls
{
    my ($base, $small) = @_;
    my %s = map { $_ => $node->background_psql('postgres') } qw(gate one two ckpt);
    my @before = segments();
    @writers = ();

    $s{gate}->query_safe("SELECT pg_advisory_lock(x'5044425041555345'::bigint + 11)");
    for my $n (1, 2)
    {
        my $w = $s{ $n == 1 ? 'one' : 'two' };
        my $from = $base + $n * 100_000;
        $w->query_safe("SET plexaridb.debug_store_pause = 'flush'");
        push @writers, $w->query_safe('SELECT pg_backend_pid()');
        next if $small;
        $w->query_safe('BEGIN');
        $w->query_safe(nodes($from, 23_000, 'Held'));
    }
    my $go = sub {
        my ($name, $n) = @_;
        my $from = $base + $n * 100_000;
        my $commit = 'COMMIT';
        if ($small)
        {
            $s{$name}->query_safe(nodes($from, 20_000, 'Small'));
            $commit = 'DO $$ BEGIN FOR i IN 0 .. 999 LOOP '
                . nodes("$from + 20000 + i * 10", 10, 'Small') . '; COMMIT; END LOOP; END $$';
        }
        $s{$name}->query_until(qr/sent/,
            "\\echo sent\n$commit;\nSELECT '$name' || 'done';\n");
    };
    $go->('one', 1);
    ok(wait_for(sub { scalar(segments()) == @before + 1 }, 'the first roll'),
       'a commit rolled the journal and is held before its flush');
    # PostgreSQL logs a checkpoint's start once it has chosen where redo
    # begins, and only then waits for the backends that hold it off.
    my $log_at = -s $node->logfile;
    $s{ckpt}->query_until(qr/sent/, "\\echo sent\nCHECKPOINT;\nSELECT 'ckpt' || 'done';\n");
    ok(wait_for(sub { $node->log_contains('checkpoint starting', $log_at) }, 'the checkpoint'),
       'a checkpoint starts after the roll');
    usleep(1_000_000);
    ok(!said($s{ckpt}, 'ckptdone'), 'and waits for the commit');
    $go->('two', 2);
    ok(wait_for(sub { scalar(segments()) == @before + 2 }, 'the second roll'),
       'a second commit rolled the journal again');
    return %s;
}

# 1. The crash.
# kill9 stops the postmaster alone, and the held sessions then leave by
# themselves, which would let the waiting checkpoint finish on its own, or a
# commit go on.  A crash of the machine stops them all at once.
for my $small (0, 1)
{
    my $which = $small ? 'commits of ten nodes' : 'commits of 23,000 nodes';
    note($which);
    my $checkpointer = $node->safe_psql('postgres',
        "SELECT pid FROM pg_stat_activity WHERE backend_type = 'checkpointer'");
    my %s = hold_two_rolls($small ? 3_000_000 : 1_000_000, $small);
    kill 'STOP', $checkpointer, @writers;
    $node->kill9;
    kill 'KILL', $checkpointer, @writers;
    start_after_crash($node);
    eval { $_->quit } for values %s;
    my ($rc, $out, $err) = $node->psql('postgres', $kept);
    is($out, '10|40|10', "$which: after the crash the graph reads, with every commit from before")
        or diag($err);
    is($node->safe_psql('postgres', "SELECT count(*) FROM pdb_nodes WHERE node_type = 'Held'"),
       '0', 'and nothing of the large commits it cut short');
    # Each session's 20,000 nodes had committed before its roll.
    is($node->safe_psql('postgres',
           "SELECT count(*) >= 40000 FROM pdb_nodes WHERE node_type = 'Small'"),
       't', 'and every node the small commits had saved') if $small;
    my @segs = segments();
    is_deeply(\@segs, [ $segs[0] .. $segs[-1] ], 'the journal has no gap');
}

# 2. The release.
my %s = hold_two_rolls(2_000_000, 0);
$s{gate}->query_safe("SELECT pg_advisory_unlock(x'5044425041555345'::bigint + 11)");
ok(wait_for(sub { said($s{one}, 'onedone') && said($s{two}, 'twodone') }, 'the commits'),
   'let go, both commits finish');
ok(wait_for(sub { said($s{ckpt}, 'ckptdone') }, 'the checkpoint'),
   'and the checkpoint completes');
$_->quit for values %s;
is($node->safe_psql('postgres', "SELECT count(*) FROM pdb_nodes WHERE node_type = 'Held'"),
   '46000', 'and their nodes are there');

# 3. TRUNCATE.
%s = map { $_ => $node->background_psql('postgres') } qw(gate trunc ckpt);
$s{gate}->query_safe("SELECT pg_advisory_lock(x'5044425041555345'::bigint + 11)");
$s{trunc}->query_safe("SET plexaridb.debug_store_pause = 'flush'");
my @before = segments();
$s{trunc}->query_until(qr/sent/,
    "\\echo sent\nTRUNCATE pdb_nodes CASCADE;\nSELECT 'trunc' || 'done';\n");
ok(wait_for(sub { (segments())[-1] > $before[-1] }, 'the roll'),
   'a TRUNCATE rolled the journal and is held before its flush');
my $log_at = -s $node->logfile;
$s{ckpt}->query_until(qr/sent/, "\\echo sent\nCHECKPOINT;\nSELECT 'ckpt' || 'done';\n");
ok(wait_for(sub { $node->log_contains('checkpoint starting', $log_at) }, 'the checkpoint'),
   'a checkpoint starts after the roll');
usleep(1_000_000);
ok(!said($s{ckpt}, 'ckptdone'), 'and waits for the TRUNCATE');
$s{gate}->query_safe("SELECT pg_advisory_unlock(x'5044425041555345'::bigint + 11)");
ok(wait_for(sub { said($s{trunc}, 'truncdone') && said($s{ckpt}, 'ckptdone') }, 'both'),
   'let go, both finish');
$_->quit for values %s;
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '0', 'and the graph is empty');

$node->stop;
done_testing();
