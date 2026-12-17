# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# An autovacuum worker pins the store it reads and registers no version.
#
# A transaction that may lead a parallel plan registers the base it pinned
# in its database's slot, so that a build superseding that base keeps a
# link to it for the transaction's workers, and journal pruning keeps the
# journal from the base's position.  An autovacuum worker never leads a
# parallel plan, so a registration of its own would only hold the link and
# the journal for nothing, take one of the slot's few entries, and count
# in pinned_versions where a test or an operator expects none.  Its
# ANALYZE of a graph table runs through the table's scan, which pins.
#
# plexaridb.debug_store_pause = 'pinned', set for the database, holds the
# worker right after its pin, so the slot is read while the worker holds
# it.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use Time::HiRes qw(usleep);

my $node = PostgreSQL::Test::Cluster->new('pin_autovacuum');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
# A worker visits each database every second and analyzes a table after
# any change to it.
$node->append_conf('postgresql.conf', "autovacuum_naptime = 1");
$node->append_conf('postgresql.conf', "autovacuum_analyze_threshold = 0");
$node->append_conf('postgresql.conf', "autovacuum_analyze_scale_factor = 0");
$node->start;

$node->safe_psql('postgres', 'CREATE DATABASE avpin');
$node->safe_psql('avpin', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE avpin SET search_path = plexaridb, public, pg_catalog');
$node->safe_psql('avpin', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'AvPin', ARRAY['AvPin'] FROM generate_series(955001, 955100) i;
});
$node->safe_psql('avpin', 'SELECT pdb_graph_store_build()');

# The test's own sessions in avpin run with the pause off.
my $off = q{SET plexaridb.debug_store_pause = off;};
my $info_sql = "$off SELECT pdb_graph_store_info()";
like($node->safe_psql('avpin', $info_sql), qr/pinned_versions=0,/,
     'fixture: the slot holds no version');

# Hold the pause point's advisory lock, then set the pause for the
# database's new backends, autovacuum workers among them.
my $pause_key = "x'5044425041555345'::bigint + 6";
my $holder = $node->background_psql('avpin');
$holder->query_safe($off);
$holder->query_safe("SELECT pg_advisory_lock($pause_key)");
$node->safe_psql('postgres',
    q{ALTER DATABASE avpin SET plexaridb.debug_store_pause = 'pinned'});

# A change makes the table due for ANALYZE.  A worker that started before
# the pause was set for the database does not stop at the pause point, and
# its ANALYZE can take in a change made after the setting, which would
# leave no work for a later worker.  So each round makes a new change and
# then looks for a stopped worker; the workers that predate the setting
# finish within a few rounds.
my $paused_sql = q{
    SELECT count(*) > 0 FROM pg_stat_activity
     WHERE datname = 'avpin' AND backend_type = 'autovacuum worker'
       AND wait_event_type = 'Lock' AND wait_event = 'advisory'};
my $paused = 0;
my $next_id = 955101;
for my $round (1 .. $PostgreSQL::Test::Utils::timeout_default / 5)
{
    $node->safe_psql('avpin', qq{$off
        INSERT INTO pdb_nodes (node_id, node_type, node_labels)
        VALUES ($next_id, 'AvPin', ARRAY['AvPin']);
    });
    $next_id++;
    for my $look (1 .. 10)
    {
        $paused = $node->safe_psql('postgres', $paused_sql) eq 't';
        last if $paused;
        usleep(500_000);
    }
    last if $paused;
}
ok($paused, 'an autovacuum worker stops after its pin');
my $av_pid = $node->safe_psql('postgres', q{
    SELECT pid FROM pg_stat_activity
     WHERE datname = 'avpin' AND backend_type = 'autovacuum worker'
       AND wait_event = 'advisory' LIMIT 1});

my $held = $node->safe_psql('avpin', $info_sql);
like($held, qr/pinned_versions=0,/,
     'an autovacuum worker that holds its pin registers no version');
unlike($held, qr/pinned_pids=[^,]*\b$av_pid\b/,
       'and the slot names no registration of it');

# Release the worker, then take the pause off the database.
$node->safe_psql('postgres', 'ALTER DATABASE avpin RESET plexaridb.debug_store_pause');
$holder->query_safe("SELECT pg_advisory_unlock($pause_key)");
$holder->quit;
ok($node->poll_query_until('postgres', qq{
    SELECT count(*) = 0 FROM pg_stat_activity
     WHERE pid = $av_pid AND wait_event = 'advisory'}),
   'the worker goes on once the lock is released');
ok($node->log_contains('plexaridb.debug_store_pause: released at pinned'),
   'the worker passed the pause point');

# A client session that may lead a parallel plan still registers, and the
# slot names it.
my $reader = $node->background_psql('avpin');
$reader->query_safe($off);
$reader->query_safe('SET max_parallel_workers_per_gather = 2');
my $reader_pid = $reader->query_safe('SELECT pg_backend_pid()');
$reader_pid =~ s/\s+//g;
$reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$reader->query_safe('SELECT count(*) FROM pdb_nodes');
my $read = $node->safe_psql('avpin', $info_sql);
like($read, qr/pinned_versions=1,/, 'a client reader registers its version');
like($read, qr/pinned_pids=$reader_pid\b/, 'and the slot names its pid');
$reader->query_safe('COMMIT');
$reader->quit;
like($node->safe_psql('avpin', $info_sql), qr/pinned_versions=0,/,
     'and its commit releases it');

$node->stop;
done_testing();
