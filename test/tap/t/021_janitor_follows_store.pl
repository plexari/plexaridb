# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# The janitor (the background worker that builds the store after writes)
# follows the store.
#
# plexaridb.csr_janitor_database defaults to '*': a launcher, connected to
# no database, watches the delta pool and starts a one-shot janitor in a
# database whose store needs a pass -- with no configuration.  A janitor
# bound to named databases only would leave a store anywhere else without
# a rebuild after its delta buffer overflows: every traversal refuses
# ("graph adjacency is incomplete") until someone runs
# pdb_graph_store_build() by hand.  This test builds a store in a database
# other than 'postgres', overflows its buffer, and waits for the rebuild.
# Then the launcher's own rules: nothing stays connected to the database
# between passes, so DROP DATABASE works once the store is rebuilt (a
# resident janitor would be "another user" of every database with a store,
# and the multi-database TAP tests could not drop theirs); it lets go of a
# database whose pass ended while the janitor was off; and it backs off a
# pass it cannot start.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More tests => 25;

my $node = PostgreSQL::Test::Cluster->new('janitor_follows');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The delta's capacity, which the edge counts below are sized against.
$node->append_conf('postgresql.conf', "plexaridb.delta_capacity = 100000");
# The default janitor settings, deliberately: no csr_janitor_database.
$node->start;

$node->safe_psql('postgres', 'CREATE DATABASE graphdb');
$node->safe_psql('graphdb', 'CREATE EXTENSION plexaridb');
my $q = sub { $node->safe_psql('graphdb',
    "SET search_path = plexaridb, public, pg_catalog;\n" . $_[0]) };

$q->(q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (21001, 'JanT', ARRAY['JanT'], '{}'::jsonb),
           (21002, 'JanT', ARRAY['JanT'], '{}'::jsonb),
           (21003, 'JanT', ARRAY['JanT'], '{}'::jsonb);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (921001, 21001, 21002, 'JANT');
    SELECT pdb_graph_store_build();
});
is($q->('SELECT pdb_graph_store_bfs(21001, 1)'), '{21001,21002}',
   'the store in graphdb serves after its build');

my $poll = sub {
    my ($cond_sql, $timeout_s) = @_;
    foreach (1 .. ($timeout_s * 2)) {
        return 1 if $q->($cond_sql) eq 't';
        select(undef, undef, undef, 0.5);
    }
    return 0;
};

# The launcher runs connected to no database; the store is fresh, so no
# janitor is connected anywhere, not even to 'postgres', which holds no
# store.
ok($poll->(q{SELECT EXISTS (SELECT 1 FROM pg_stat_activity
                            WHERE backend_type = 'pdb_csr_janitor launcher'
                              AND datname IS NULL)}, 30),
   'the launcher runs, connected to no database');
is($q->(q{SELECT count(*) FROM pg_stat_activity
          WHERE backend_type = 'pdb_csr_janitor'}), '0',
   'and no janitor holds a database while the store is fresh');

# Overflow the buffer with real edges: an edge is two entries (one a
# direction), so 50,100 edges pass the 100,000-entry capacity at commit,
# the store goes stale and the last entries are dropped to the journal.
$q->(q{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 930000 + g, 21001, 21003, 'JANT' FROM generate_series(1, 50100) g;
});
# The janitor rebuilds within its interval once the store is stale; the
# poll allows the last adds, the stale flag and the build a minute.
ok($poll->(q{SELECT pdb_graph_store_info() LIKE '%stale=no%'
                AND pdb_graph_store_info() LIKE '%delta_pending=0%'}, 60),
   'the overflowed store in graphdb is rebuilt by the janitor, unasked');
like($q->('SELECT pdb_graph_store_info()'), qr/dropped=0/,
     'the rebuild cleared the dropped count');
is($q->('SELECT pdb_graph_store_bfs(21001, 1)'), '{21001,21002,21003}',
   'the edges the overflow carried are in the new base');
# The pass is over and the janitor gone: the database can be dropped.  The
# launcher's session lock on the database is released within an interval
# of the janitor's exit; a DROP that arrives before then waits on it.
my ($ret, $out, $err) = $node->psql('postgres', 'DROP DATABASE graphdb',
                                    timeout => 60);
is($ret, 0, 'DROP DATABASE succeeds once the janitor has left')
    or diag($err);

# A pass that ends after the janitor is switched off still lets go of its
# database.  The launcher releases the session lock when it reaps a
# finished pass, so it reaps on every tick, enabled or not: a reap only
# inside its scan, which it skips while plexaridb.csr_janitor_enabled is
# off, would keep the lock, and every DROP DATABASE of that database would
# wait until the setting came back on.
# The pass is held at the build's closing stamp (an UPDATE of
# pdb_store_node_epoch) by a SHARE lock the test owns, which lets every
# reader through.
$node->safe_psql('postgres', 'CREATE DATABASE graphdb2');
$node->safe_psql('graphdb2', 'CREATE EXTENSION plexaridb');
my $q2 = sub { $node->safe_psql('graphdb2',
    "SET search_path = plexaridb, public, pg_catalog;\n" . $_[0]) };
$q2->(q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (21101, 'JanU', ARRAY['JanU'], '{}'::jsonb),
           (21102, 'JanU', ARRAY['JanU'], '{}'::jsonb);
    SELECT pdb_graph_store_build();
});
my $holder = $node->background_psql('graphdb2');
$holder->query_safe('BEGIN');
$holder->query_safe('LOCK TABLE plexaridb.pdb_store_node_epoch IN SHARE MODE');
$q2->(q{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 940000 + g, 21101, 21102, 'JANU' FROM generate_series(1, 50100) g;
});
my $blocked = 0;
foreach (1 .. 120) {
    if ($node->safe_psql('postgres', q{
            SELECT EXISTS (SELECT 1 FROM pg_stat_activity
                           WHERE backend_type = 'pdb_csr_janitor'
                             AND datname = 'graphdb2'
                             AND wait_event_type = 'Lock')}) eq 't') {
        $blocked = 1;
        last;
    }
    select(undef, undef, undef, 0.5);
}
ok($blocked, 'a janitor pass in graphdb2 waits on the lock the test holds');
$node->safe_psql('postgres',
    'ALTER SYSTEM SET plexaridb.csr_janitor_enabled = off');
$node->safe_psql('postgres', 'SELECT pg_reload_conf()');
sleep(2);           # the launcher takes the reload at its next wake
$holder->query_safe('COMMIT');
$holder->quit;
foreach (1 .. 120) {
    last if $node->safe_psql('postgres', q{
        SELECT NOT EXISTS (SELECT 1 FROM pg_stat_activity
                           WHERE backend_type = 'pdb_csr_janitor')}) eq 't';
    select(undef, undef, undef, 0.5);
}
($ret, $out, $err) = $node->psql('postgres',
    "SET lock_timeout = '10s'; DROP DATABASE graphdb2", timeout => 60);
is($ret, 0, 'DROP DATABASE succeeds after a pass that ended with the janitor off')
    or diag($err);
$node->safe_psql('postgres', 'ALTER SYSTEM RESET plexaridb.csr_janitor_enabled');
$node->safe_psql('postgres', 'SELECT pg_reload_conf()');

# A store that has outgrown its base is rebuilt before it overflows.  A
# database with no base gets one once it holds
# plexaridb.csr_rebuild_min_entries (10,000) changes; a base is rebuilt when
# its changes reach the base's own size, and not before; with the setting 0
# only an overflow rebuilds.  Each write is a node, one delta entry.
$node->safe_psql('postgres', 'CREATE DATABASE graphdb3');
$node->safe_psql('graphdb3', 'CREATE EXTENSION plexaridb');
my $q3 = sub { $node->safe_psql('graphdb3',
    "SET search_path = plexaridb, public, pg_catalog;\n" . $_[0]) };
my $info3 = sub {
    my $i = $q3->('SELECT pdb_graph_store_info()');
    my ($nodes) = $i =~ /\bnodes=(\d+)/;
    my ($pending) = $i =~ /delta_pending=(\d+)/;
    return ($nodes // -1, $pending // -1);
};
my $nodes3 = sub {
    my ($lo, $n) = @_;
    $q3->(qq{INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
             SELECT $lo + g, 'JanG', ARRAY['JanG'], '{}'::jsonb
               FROM generate_series(1, $n) g});
};
my $until3 = sub {
    my ($want_nodes) = @_;
    foreach (1 .. 120) {
        my ($n, $p) = $info3->();
        return 1 if $n == $want_nodes && $p == 0;
        select(undef, undef, undef, 0.5);
    }
    return 0;
};
$nodes3->(2100000, 12000);
ok($until3->(12000),
   'a database with no base gets one once it holds csr_rebuild_min_entries changes');
$nodes3->(2112000, 5000);
sleep(4);           # several intervals: a pass would have run
my ($b3, $p3) = $info3->();
is("$b3/$p3", '12000/5000',
   'and fewer changes than its base holds leave the base as it is');
$nodes3->(2117000, 8000);
ok($until3->(25000),
   'changes that reach the base\'s size rebuild it before any overflow');
$node->safe_psql('postgres',
    'ALTER SYSTEM SET plexaridb.csr_rebuild_min_entries = 0');
$node->safe_psql('postgres', 'SELECT pg_reload_conf()');
sleep(2);
$nodes3->(2125000, 30000);
sleep(4);
($b3, $p3) = $info3->();
is("$b3/$p3", '25000/30000',
   'with csr_rebuild_min_entries 0 only an overflow rebuilds');
$node->safe_psql('postgres',
    'ALTER SYSTEM RESET plexaridb.csr_rebuild_min_entries');
$node->safe_psql('postgres', 'SELECT pg_reload_conf()');
($ret, $out, $err) = $node->psql('postgres',
    "SET lock_timeout = '10s'; DROP DATABASE graphdb3", timeout => 60);
is($ret, 0, 'DROP DATABASE succeeds after the rebuilds') or diag($err);

# A DROP DATABASE that meets a janitor pass while the janitor connects.
# InitPostgres takes the database object's lock (RowExclusive) to connect,
# and a request queues behind a conflicting waiter.  A janitor connecting
# while a DROP waits on a lock some other process holds on the database
# queues behind the DROP; if that process waits for the janitor, the three
# wait in a ring the deadlock detector cannot see (one edge is a poll, not a
# lock), and only the DROP's lock_timeout ends it.  No process the janitor
# waits for may hold that lock.  plexaridb.debug_janitor_pause = connect
# holds the janitor before it connects until some backend waits on an
# object lock: the interleaving, every run.  The waits on the database's
# lock are read from pg_locks while the DROP runs.
my $pg = sub { $node->safe_psql('postgres', $_[0]) };
my $set_pause = sub {
    my ($point) = @_;
    $pg->("ALTER SYSTEM SET plexaridb.debug_janitor_pause = '$point'");
    $pg->('SELECT pg_reload_conf()');
    # a new session is forked once the postmaster has the new value
    foreach (1 .. 100) {
        last if $pg->('SHOW plexaridb.debug_janitor_pause') eq $point;
        select(undef, undef, undef, 0.1);
    }
};
my $log_wait = sub {
    my ($off, $re, $timeout_s) = @_;
    foreach (1 .. ($timeout_s * 10)) {
        return 1 if slurp_file($node->logfile, $off) =~ $re;
        select(undef, undef, undef, 0.1);
    }
    return 0;
};
# A pass due in a database: a database with no base gets one once it holds
# plexaridb.csr_rebuild_min_entries (10,000) changes.
my $make_due = sub {
    my ($db, $lo) = @_;
    $node->safe_psql($db, qq{
        INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
        SELECT $lo + g, 'JanP', ARRAY['JanP'], '{}'::jsonb
          FROM generate_series(1, 12000) g});
};

$pg->('CREATE DATABASE graphdb4');
$node->safe_psql('graphdb4', 'CREATE EXTENSION plexaridb');
my $oid4 = $pg->(q{SELECT oid FROM pg_database WHERE datname = 'graphdb4'});
$set_pause->('connect');
my $off4 = -s $node->logfile;
$make_due->('graphdb4', 2200000);
ok($log_wait->($off4, qr/debug_janitor_pause: holding the janitor for database \S+ at connect/, 60),
   'a janitor pass in graphdb4 is held before it connects');
my $dropper = $node->background_psql('postgres', on_error_stop => 0);
$dropper->query_until(qr/dropping/,
    "SET lock_timeout = '10s';\n\\echo dropping\nDROP DATABASE graphdb4;\n");
# Every wait on graphdb4's lock, by mode and process, until the DROP ends.
my %waits;
foreach (1 .. 150) {
    my $rows = $pg->(qq{
        SELECT string_agg(format('%s %s %s (pid %s)',
                                 coalesce(a.backend_type, 'a process not yet connected'),
                                 CASE WHEN l.granted THEN 'holds' ELSE 'waits for' END,
                                 l.mode, l.pid), E'\n')
          FROM pg_locks l LEFT JOIN pg_stat_activity a ON a.pid = l.pid
         WHERE l.locktype = 'object' AND l.classid = 'pg_database'::regclass
           AND l.objid = $oid4});
    $waits{$_} = 1 foreach grep { $_ ne '' } split /\n/, $rows;
    # until the database is gone, or the DROP has stopped waiting
    last if $pg->(qq{SELECT NOT EXISTS (SELECT 1 FROM pg_database WHERE oid = $oid4)}) eq 't';
    last if (grep { / waits for / } keys %waits) && $pg->(qq{
        SELECT NOT EXISTS (SELECT 1 FROM pg_locks
                            WHERE locktype = 'object' AND objid = $oid4
                              AND mode = 'AccessExclusiveLock' AND NOT granted)}) eq 't';
    select(undef, undef, undef, 0.1);
}
my @behind = grep { / waits for / && !/^client backend waits for AccessExclusiveLock/ }
             sort keys %waits;
is(scalar(@behind), 0, 'no process waits on graphdb4\'s lock behind the DROP')
    or diag("graphdb4's object lock:\n  " . join("\n  ", sort keys %waits));
my ($gone) = $dropper->query(q{SELECT count(*) FROM pg_database WHERE datname = 'graphdb4'});
is($gone, '0', 'DROP DATABASE succeeds while a janitor pass connects to the database')
    or diag($dropper->{stderr});
$dropper->quit;
$set_pause->('off');
$log_wait->($off4, qr/debug_janitor_pause: released at connect/, 30);
$node->psql('postgres', 'DROP DATABASE IF EXISTS graphdb4', timeout => 60);

# A DROP that takes the database's lock after the janitor has connected
# and before the janitor takes it: the janitor's attempt does not wait, it
# exits before any work, and the DROP -- which counts the database's
# sessions for up to five seconds -- goes ahead.
# plexaridb.debug_janitor_pause = lock holds the janitor at that point until
# another process holds or awaits the lock.
$pg->('CREATE DATABASE graphdb5');
$node->safe_psql('graphdb5', 'CREATE EXTENSION plexaridb');
$set_pause->('lock');
my $off5 = -s $node->logfile;
$make_due->('graphdb5', 2250000);
ok($log_wait->($off5, qr/debug_janitor_pause: holding the janitor for database \S+ at lock/, 60),
   'a janitor pass in graphdb5 is held after it connects, before it takes its lock');
($ret, $out, $err) = $node->psql('postgres',
    "SET lock_timeout = '10s'; DROP DATABASE graphdb5", timeout => 60);
is($ret, 0, 'DROP DATABASE succeeds while a connected janitor has not taken its lock')
    or diag($err);
ok($log_wait->($off5, qr/pdb_csr_janitor: database graphdb5 is being dropped or altered; no pass/, 10),
   'and the janitor gives way to the DROP before any work');
$set_pause->('off');

# A pass ends on SIGTERM.  The one-shot janitor takes SIGTERM as a backend
# does (die), so pg_terminate_backend and a shutdown end a pass at its next
# interrupt check rather than when the pass is done.
$pg->('CREATE DATABASE graphdb6');
$node->safe_psql('graphdb6', 'CREATE EXTENSION plexaridb');
$set_pause->('pass');
my $off6 = -s $node->logfile;
$make_due->('graphdb6', 2300000);
ok($log_wait->($off6, qr/debug_janitor_pause: holding the janitor for database \S+ at pass/, 60),
   'a janitor pass in graphdb6 is held after it connects');
$set_pause->('off');
$pg->(q{SELECT pg_terminate_backend(pid) FROM pg_stat_activity
         WHERE backend_type = 'pdb_csr_janitor' AND datname = 'graphdb6'});
my $ended = 0;
foreach (1 .. 50) {
    if ($pg->(q{SELECT NOT EXISTS (SELECT 1 FROM pg_stat_activity
                                   WHERE backend_type = 'pdb_csr_janitor'
                                     AND datname = 'graphdb6')}) eq 't') {
        $ended = 1;
        last;
    }
    select(undef, undef, undef, 0.1);
}
ok($ended, 'pg_terminate_backend ends a janitor pass within five seconds');
($ret, $out, $err) = $node->psql('postgres',
    "SET lock_timeout = '10s'; DROP DATABASE graphdb6", timeout => 60);
is($ret, 0, 'DROP DATABASE succeeds after the terminated pass') or diag($err);

$node->stop;

# A pass the launcher cannot start -- no free worker slot -- backs off as a
# pass that left work does, and each attempt is logged with the next
# delay, rather than being asked for again on every tick (the interval's
# floor is 100 ms) behind a single warning.  Two worker slots are the static
# workers' -- the logical replication launcher and the janitor launcher;
# an empty plexaridb.wal_apply_database registers no WAL-apply worker,
# whose exit would free a third -- so no pass can start here.
my $tight = PostgreSQL::Test::Cluster->new('janitor_no_slot');
$tight->init;
$tight->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.delta_capacity = 100000
max_worker_processes = 2
plexaridb.wal_apply_database = ''
plexaridb.csr_janitor_interval_ms = 100
});
$tight->start;
$tight->safe_psql('postgres', 'CREATE DATABASE gdb');
$tight->safe_psql('gdb', 'CREATE EXTENSION plexaridb');
$tight->safe_psql('gdb', q{
    SET search_path = plexaridb, public, pg_catalog;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (21201, 'JanV', ARRAY['JanV'], '{}'::jsonb),
           (21202, 'JanV', ARRAY['JanV'], '{}'::jsonb);
    SELECT pdb_graph_store_build();
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 950000 + g, 21201, 21202, 'JANV' FROM generate_series(1, 50100) g;
});
my $attempt = qr/no free worker slot for database gdb; next attempt in \d+ ms/;
my $first = 0;
foreach (1 .. 120) {
    if (slurp_file($tight->logfile) =~ $attempt) { $first = 1; last; }
    select(undef, undef, undef, 0.5);
}
ok($first, 'a pass that cannot start is logged with the delay to the next attempt');
sleep(3);
my $attempts = () = slurp_file($tight->logfile) =~ /$attempt/g;
cmp_ok($attempts, '<=', 2,
       'and the launcher backs off instead of asking every tick');
$tight->stop;
