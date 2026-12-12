# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 036_store_flusher.pl — the store's journal flushed behind the WAL.
#
# A commit that writes the store pays the WAL's flush alone once the store
# flusher has armed its store; the flusher makes the journal durable behind
# it, and no checkpoint completes past an entry it has not flushed.  So:
#
#   1. the flusher runs, holds no transaction start, xid or snapshot, and an
#      armed store's commits flush nothing of their own;
#   2. a stopped flusher holds every checkpoint and no commit;
#   3. commits the flusher never flushed survive a crash that loses the page
#      cache: the files cut back to the last durable point, redo refills
#      them, property bytes included -- after a checkpoint the flusher let
#      pass, too;
#   4. with the flusher gone, commits flush themselves, and it comes back;
#   5. under synchronous_commit = off a crash keeps the tables and the
#      store in agreement;
#   6. a database dropped while the flusher runs leaves no durable point,
#      and the next one bound to its slot keeps its writes;
#   7. a clean stop flushes what the armed commits left: the shutdown
#      checkpoint passes the flusher only after its exit, and the next start
#      runs no redo, so nothing else would bring those commits back.
#
# PostgreSQL 15 and later (the flusher needs the store's WAL records).

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;
use Time::HiRes qw(usleep);

my $node = PostgreSQL::Test::Cluster->new('flusher');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
plexaridb.csr_journal_flush_ms = 200
});
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
my $oid = $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = 'postgres'");
my $csr = $node->data_dir . '/pdb_csr';

$node->safe_psql('postgres', q{
    SELECT pdb_create_node(g, 'TapFl', jsonb_build_object('k', g)) FROM generate_series(1, 50) g;
});

my $flusher_pid = sub {
    return $node->safe_psql('postgres',
        "SELECT pid FROM pg_stat_activity WHERE backend_type = 'plexaridb store flusher'");
};

# The session's own journal flushes over n commits of one edge each.
my $own_flushes = sub {
    my ($n, $type) = @_;
    my $sql = join("\n", map { "SELECT pdb_create_edge(1, 2, '$type');" } 1 .. $n);
    my $out = $node->safe_psql('postgres', qq{
        $sql
        SELECT journal_fsyncs FROM pdb_store_publish_stats();
    });
    return (split(/\n/, $out))[-1];
};

# Commits until one flushes nothing of its own: the flusher armed the store.
my $wait_armed = sub {
    my ($type) = @_;
    for (1 .. 100)
    {
        return 1 if $own_flushes->(1, $type) eq '0';
        usleep(100_000);
    }
    return 0;
};

# ---------------------------------------------------------------------------
# 1. The flusher, and an armed store's commits.
# ---------------------------------------------------------------------------
ok($flusher_pid->() =~ /^\d+$/, 'the store flusher runs');
is($node->safe_psql('postgres', q{
       SELECT xact_start IS NULL AND backend_xid IS NULL AND backend_xmin IS NULL
         FROM pg_stat_activity WHERE backend_type = 'plexaridb store flusher'}),
   't', 'it shows no transaction start, xid or snapshot');
ok($wait_armed->('tap_arm'), 'the store is armed: a commit flushes nothing of its own');
is($own_flushes->(20, 'tap_armed'), '0', 'twenty armed commits, no flush of their own');
is($node->safe_psql('postgres', "SELECT count(*) FROM pdb_edges WHERE edge_type = 'tap_armed'"),
   '20', 'and every edge is there');

# ---------------------------------------------------------------------------
# 2. A stopped flusher holds checkpoints, not commits.
# ---------------------------------------------------------------------------
my $fpid = $flusher_pid->();
kill 'STOP', $fpid;
is($own_flushes->(5, 'tap_stopped'), '0', 'commits go on while the flusher is stopped');
{
    my ($stdout, $stderr, $timed_out);
    $node->psql('postgres', 'CHECKPOINT', stdout => \$stdout, stderr => \$stderr,
                timeout => 3, timed_out => \$timed_out);
    ok($timed_out, 'a checkpoint waits for the stopped flusher');
}
kill 'CONT', $fpid;
{
    my ($stdout, $stderr, $timed_out);
    my $ret = $node->psql('postgres', 'CHECKPOINT', stdout => \$stdout, stderr => \$stderr,
                          timeout => 30, timed_out => \$timed_out);
    ok(!$timed_out && $ret == 0, 'and goes through once it runs again');
}

# ---------------------------------------------------------------------------
# 3. A crash that loses the page cache.  Commits the flusher made durable --
#    by its periodic flush, then by the flush a checkpoint waited for -- and
#    a copy of every store file as it then stood, which is what is on disk;
#    the flusher stopped; commits it never flushes, edges and node
#    properties; the crash; the files put back as the copy had them (what a
#    lost page cache leaves); the restart.
# ---------------------------------------------------------------------------
sub snapshot_files
{
    my %copy;
    for my $f (glob("$csr/plexaridb_graph_store_${oid}_1.*"))
    {
        open(my $fh, '<:raw', $f) or die "$f: $!";
        local $/;
        $copy{$f} = <$fh>;
        close($fh);
    }
    return \%copy;
}

# Whether the copy's durable point is past the copy's journal entry adding
# edge $eid: the point's later valid record (magic, version, counter, seq,
# reserved, offset), then the entry's position in the copied segments.
sub covered
{
    my ($copy, $eid) = @_;
    my ($point) = grep { /\.delta\.durable$/ } keys %$copy;
    return 0 unless defined $point;
    my ($best_counter, $pseq, $poff) = (-1, 0, 0);
    for my $r (0, 1)
    {
        my $rec = substr($copy->{$point}, $r * 512, 48);
        next if length($rec) < 48;
        my ($magic, $version, $counter, $seq, undef, $offset) = unpack('L L Q L L q', $rec);
        next unless $magic == 0x50445054 && $version == 1;
        ($best_counter, $pseq, $poff) = ($counter, $seq, $offset) if $counter > $best_counter;
    }
    return 0 if $best_counter < 0;
    for my $f (keys %$copy)
    {
        next unless $f =~ /\.delta\.(\d+)$/;
        my $seq = $1 + 0;
        my $buf = $copy->{$f};
        my (undef, $version) = unpack('L L', $buf);
        my $h = $version == 3 ? 16 : $version == 4 ? 24 : 48;
        for (my $off = $h, my $k = 0; $off + 48 <= length($buf); $off += 48, $k++)
        {
            my (undef, $op, undef, undef, undef, undef, $id) =
                unpack('L c c s q q q', substr($buf, $off, 48));
            next unless $op == 1 && $id == $eid;
            return $seq < $pseq || ($seq == $pseq && $k < $poff);
        }
    }
    return 0;
}

sub restore_files
{
    my ($copy) = @_;
    for my $f (glob("$csr/plexaridb_graph_store_${oid}_1.*"))
    {
        next if $f =~ /\.bin$/ || exists $copy->{$f};
        unlink($f) if $f =~ /\.(delta|blob)\.\d+$/;
    }
    for my $f (keys %$copy)
    {
        next if $f =~ /\.bin$/;
        open(my $fh, '>:raw', $f) or die "$f: $!";
        print $fh $copy->{$f};
        close($fh);
    }
}

for my $variant ('periodic flush', 'checkpoint')
{
    my $type = $variant eq 'checkpoint' ? 'tap_lost_ck' : 'tap_lost';
    my $base = $variant eq 'checkpoint' ? 9362000 : 9361000;
    $node->safe_psql('postgres', "SELECT pdb_create_edge(3, 4, '$type')");
    my $eid = $node->safe_psql('postgres',
        "SELECT edge_id FROM pdb_edges WHERE edge_type = '$type'");
    if ($variant eq 'checkpoint')
    {
        $node->safe_psql('postgres', 'CHECKPOINT');
    }
    else
    {
        usleep(1_000_000);  # past csr_journal_flush_ms: the flusher's lap
    }
    my $copy = snapshot_files();
    ok(covered($copy, $eid), "$variant: the durable point on disk covers the edge before the stop");
    my $fpid2 = $flusher_pid->();
    kill 'STOP', $fpid2;
    $node->safe_psql('postgres', qq{
        SELECT pdb_create_edge(g, g + 1, '$type') FROM generate_series(5, 14) g;
        INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
        SELECT $base + g, 'TapLost', ARRAY['TapLost'], jsonb_build_object('v', g)
          FROM generate_series(1, 200) g;
        UPDATE pdb_nodes SET properties = properties || '{"w": 2}'::jsonb
         WHERE node_id BETWEEN $base + 1 AND $base + 100;
    });
    $node->kill9;
    kill 'KILL', $fpid2;
    # The postmaster's other children exit on its death.
    my $waited = 0;
    while ($waited++ < 100 && kill(0, $fpid2)) { usleep(100_000); }
    usleep(1_000_000);
    restore_files($copy);
    start_after_crash($node);
    my $want = 11;
    is($node->safe_psql('postgres', "SELECT count(*) FROM pdb_edges WHERE edge_type = '$type'"),
       $want, "$variant: every edge survives a lost page cache, before the copy and after");
    is($node->safe_psql('postgres', qq{
           SELECT count(*) FROM pdb_nodes
            WHERE node_id BETWEEN $base + 1 AND $base + 200
              AND properties ->> 'v' = (node_id - $base)::text
              AND coalesce(properties ->> 'w', '-') =
                  CASE WHEN node_id <= $base + 100 THEN '2' ELSE '-' END}),
       '200', "$variant: every node with its last properties");
    is($node->safe_psql('postgres', qq{
           SELECT count(*) FROM pdb_cypher('MATCH (a)-[r:$type]->(b) RETURN r')}),
       $want, "$variant: the store reads every edge");
}

# ---------------------------------------------------------------------------
# 4. The flusher terminated: commits flush themselves, until it is back.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres',
    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE backend_type = 'plexaridb store flusher'");
ok($node->poll_query_until('postgres',
       "SELECT count(*) = 0 FROM pg_stat_activity WHERE backend_type = 'plexaridb store flusher'"),
   'the flusher is gone');
my $self = $own_flushes->(3, 'tap_gone');
cmp_ok($self, '>=', 1, 'with the flusher gone a commit flushes itself');
ok($node->poll_query_until('postgres',
       "SELECT count(*) = 1 FROM pg_stat_activity WHERE backend_type = 'plexaridb store flusher'"),
   'the flusher comes back');
ok($wait_armed->('tap_back'), 'and arms the store again');

# ---------------------------------------------------------------------------
# 5. synchronous_commit = off, then a crash: the tables and the store agree.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', 'CREATE TABLE tap_async (id int PRIMARY KEY)');
{
    my $sql = "SET synchronous_commit = off;\n" . join("\n", map {
        "BEGIN; INSERT INTO tap_async VALUES ($_); SELECT pdb_create_edge(6, 7, 'tap_async'); COMMIT;"
    } 1 .. 300);
    $node->safe_psql('postgres', $sql);
}
$node->kill9;
start_after_crash($node);
my ($rows, $edges) = split(/\|/, $node->safe_psql('postgres', q{
    SELECT (SELECT count(*) FROM tap_async),
           (SELECT count(*) FROM pdb_edges WHERE edge_type = 'tap_async')}));
cmp_ok($rows, '>', 0, 'synchronous_commit off: the crash kept commits');
is($edges, $rows, "synchronous_commit off: the store kept what the table kept ($rows)");

# ---------------------------------------------------------------------------
# 6. A database dropped under the flusher, another bound to its slot.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', 'CREATE DATABASE tap_fl_a');
$node->safe_psql('tap_fl_a', 'CREATE EXTENSION plexaridb');
my $oid_a = $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = 'tap_fl_a'");
$node->safe_psql('tap_fl_a', q{
    SET search_path = plexaridb, public;
    SELECT pdb_create_node(g, 'TapA', '{}'::jsonb) FROM generate_series(1, 5) g;
    SELECT pdb_create_edge(1, 2, 'tap_a');
});
usleep(500_000);    # the flusher's lap arms it
$node->safe_psql('postgres', 'DROP DATABASE tap_fl_a');
ok(!-e "$csr/plexaridb_graph_store_${oid_a}_1.delta.durable",
   'the dropped database leaves no durable point');
$node->safe_psql('postgres', 'CREATE DATABASE tap_fl_b');
$node->safe_psql('tap_fl_b', 'CREATE EXTENSION plexaridb');
$node->safe_psql('tap_fl_b', q{
    SET search_path = plexaridb, public;
    SELECT pdb_create_node(g, 'TapB', '{}'::jsonb) FROM generate_series(1, 5) g;
    SELECT pdb_create_edge(1, 2, 'tap_b');
    SELECT pdb_create_edge(2, 3, 'tap_b');
});
usleep(500_000);
ok(!-e "$csr/plexaridb_graph_store_${oid_a}_1.delta.durable",
   'and the flusher writes none for it afterwards');
$node->safe_psql('postgres', 'CHECKPOINT');
$node->safe_psql('tap_fl_b', "SELECT plexaridb.pdb_create_edge(3, 4, 'tap_b')");
$node->kill9;
start_after_crash($node);
is($node->safe_psql('tap_fl_b', "SELECT count(*) FROM plexaridb.pdb_edges WHERE edge_type = 'tap_b'"),
   '3', 'the database bound to the slot next keeps every edge through a crash');

# ---------------------------------------------------------------------------
# 7. A clean stop with armed commits the flusher has not flushed: its exit
#    flushes them before the shutdown checkpoint, and the next start (no
#    redo) cuts nothing it needs.
# ---------------------------------------------------------------------------
ok($wait_armed->('tap_stop_arm'), 'armed again before the stop');
# No periodic flush and no checkpoint until the stop: only the exit's flush
# can keep these.
$node->safe_psql('postgres', 'ALTER SYSTEM SET plexaridb.csr_journal_flush_ms = 60000');
$node->reload;
usleep(300_000);
is($own_flushes->(25, 'tap_stop'), '0', 'twenty-five armed commits');
$node->stop('fast');
$node->start;
is($node->safe_psql('postgres', "SELECT count(*) FROM pdb_edges WHERE edge_type = 'tap_stop'"),
   '25', 'a fast stop and a start keep every armed commit');
$node->safe_psql('postgres', 'ALTER SYSTEM RESET plexaridb.csr_journal_flush_ms');
$node->reload;

# ---------------------------------------------------------------------------
# 8. A checkpoint in flight is flushed for once.  The flusher holds every
#    checkpoint until a lap that began after its redo pointer was chosen;
#    the laps after it flush only entries above the pointer, which that
#    checkpoint does not need, so it makes one and keeps its interval (a
#    minute here, so none other runs).  A spread checkpoint over dirty
#    buffers: one flushing lap from before it starts until it completes, an
#    entry written before it covered by the durable point when it does, and
#    the page cache lost after it: every commit back, those written during
#    it from the WAL.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', q{
    ALTER SYSTEM SET shared_buffers = '64MB';
    ALTER SYSTEM SET checkpoint_timeout = '30s';
    ALTER SYSTEM SET checkpoint_completion_target = 0.9;
    ALTER SYSTEM SET log_checkpoints = on;
    ALTER SYSTEM SET log_min_messages = debug1;
    ALTER SYSTEM SET plexaridb.csr_journal_flush_ms = 60000;
});
$node->restart;
ok($wait_armed->('tap_held_arm'), 'armed after the restart');
$node->safe_psql('postgres', 'CHECKPOINT');
$node->safe_psql('postgres', "SELECT pdb_create_edge(5, 6, 'tap_held_before')");
my $held_eid = $node->safe_psql('postgres',
    "SELECT edge_id FROM pdb_edges WHERE edge_type = 'tap_held_before'");
my $held_off = -s $node->logfile;
# Dirty buffers for the checkpoint to spread its writes over.
$node->safe_psql('postgres', q{
    CREATE TABLE tap_held_fill (g int, pad text);
    INSERT INTO tap_held_fill SELECT g, repeat('x', 500) FROM generate_series(1, 40000) g;
});
my $started = $node->wait_for_log(qr/checkpoint starting: time/, $held_off);
$node->safe_psql('postgres', join("\n",
    map { "SELECT pdb_create_edge($_, $_ + 1, 'tap_held_during');" } 20 .. 29));
my $completed = $node->wait_for_log(qr/checkpoint complete/, $started);
my $held_log = substr(slurp_file($node->logfile), $held_off, $completed - $held_off);
my $laps = () = $held_log =~ /pdb_store_flusher: a flushing lap/g;
is($laps, 1, 'one flushing lap from before the checkpoint until it completes, not one a loop');
my $held_copy = snapshot_files();
ok(covered($held_copy, $held_eid),
   'the entry written before the checkpoint is within the durable point when it completes');
my $fpid8 = $flusher_pid->();
kill 'STOP', $fpid8;
$node->safe_psql('postgres', "SELECT pdb_create_edge(40, 41, 'tap_held_after')");
$node->kill9;
kill 'KILL', $fpid8;
{
    my $waited = 0;
    while ($waited++ < 100 && kill(0, $fpid8)) { usleep(100_000); }
}
usleep(1_000_000);
restore_files($held_copy);
start_after_crash($node);
is($node->safe_psql('postgres', q{
       SELECT string_agg(edge_type || ':' || n, ',' ORDER BY edge_type)
         FROM (SELECT edge_type, count(*) AS n FROM pdb_edges
                WHERE edge_type IN ('tap_held_before', 'tap_held_during', 'tap_held_after')
                GROUP BY 1) c}),
   'tap_held_after:1,tap_held_before:1,tap_held_during:10',
   'after a lost page cache every edge is back: before, during and after the checkpoint');
is($node->safe_psql('postgres', q{
       SELECT count(*) FROM pdb_cypher('MATCH (a)-[r:tap_held_during]->(b) RETURN r')}),
   '10', 'and the store reads those written during it');
$node->safe_psql('postgres', q{
    DROP TABLE tap_held_fill;
    ALTER SYSTEM RESET shared_buffers;
    ALTER SYSTEM RESET checkpoint_timeout;
    ALTER SYSTEM RESET checkpoint_completion_target;
    ALTER SYSTEM RESET log_checkpoints;
    ALTER SYSTEM RESET log_min_messages;
    ALTER SYSTEM RESET plexaridb.csr_journal_flush_ms;
});

$node->stop;
done_testing();
