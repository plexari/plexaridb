# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# The WAL apply worker ends when it is told to, and loses no change by it.
#
# PostgreSQL flushes WAL by whole pages while no commit asks for more, so the
# last record flushed can be there in part.  A decoding read that meets one
# waits for the rest, which during a shutdown may never be flushed: the
# worker must end inside that wait, or the server does not stop.
#
# PostgreSQL moves a replication slot at once, whatever becomes of the
# transaction that read it.  A worker that ended, or failed, between reading
# changes and committing their change log rows must find them in the slot
# again.
#
# This runs in TAP because it ends the worker and stops the server.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('worker_stops');
$node->init(allows_streaming => 'logical');
$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_janitor_enabled = off
autovacuum = off
});
$node->start;
# Recent minor releases refuse an output plugin that output_plugin_libraries
# does not name; older ones do not know the setting.
if ($node->safe_psql('postgres',
        "SELECT count(*) FROM pg_settings WHERE name = 'output_plugin_libraries'") eq '1')
{
    $node->append_conf('postgresql.conf',
        "output_plugin_libraries = 'pgoutput, test_decoding, pdb_logical'");
}
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
$node->safe_psql('postgres', q{
    CREATE TABLE public.ws_item (id int PRIMARY KEY, name text);
    INSERT INTO public.ws_item VALUES (1, 'a');
});
$node->append_conf('postgresql.conf', q{
plexaridb.wal_apply_enabled = on
plexaridb.wal_apply_auto_refresh = off
plexaridb.wal_apply_auto_rebuild_csr = off
plexaridb.wal_apply_idle_interval_ms = 20
});
$node->restart;

my $slot_at = q{SELECT confirmed_flush_lsn FROM pg_replication_slots
                 WHERE slot_name = 'pdb_apply_postgres'};
$node->poll_query_until('postgres', "SELECT ($slot_at) IS NOT NULL")
  or die 'the worker did not create its slot';

# With no graph registered, the slot still moves and releases its WAL.
$node->safe_psql('postgres', q{INSERT INTO public.ws_item VALUES (2, 'b')});
my $lsn = $node->safe_psql('postgres', 'SELECT pg_current_wal_flush_lsn()');
ok($node->poll_query_until('postgres', "SELECT ($slot_at) >= '$lsn'"),
   'with no graph registered the slot moves');

$node->safe_psql('postgres',
    q{SELECT * FROM pdb_mapped_graph_auto_register('ws', ARRAY['public'])});

sub logged
{
    my ($pk) = @_;
    return "SELECT count(*) FROM pdb_mapped_change_log WHERE source_pk = '$pk'";
}
sub worker_pid
{
    $node->poll_query_until('postgres',
        q{SELECT count(*) = 1 FROM pg_stat_activity WHERE backend_type LIKE 'pdb_wal_apply%'})
      or die 'no worker';
    return $node->safe_psql('postgres',
        q{SELECT pid FROM pg_stat_activity WHERE backend_type LIKE 'pdb_wal_apply%'});
}

# 1. A change whose change log row cannot be written: the worker fails, and
# logs the change once it can.
$node->safe_psql('postgres', q{
    CREATE FUNCTION public.ws_refuse() RETURNS trigger LANGUAGE plpgsql AS
        $$ BEGIN RAISE EXCEPTION 'refused by the test'; END $$;
    CREATE TRIGGER ws_refuse BEFORE INSERT ON pdb_mapped_change_log
        FOR EACH ROW WHEN (NEW.source_pk = '3') EXECUTE FUNCTION public.ws_refuse();
});
my $offset = -s $node->logfile;
$node->safe_psql('postgres', q{INSERT INTO public.ws_item VALUES (3, 'c')});
$node->wait_for_log(qr/refused by the test/, $offset);
$node->safe_psql('postgres', 'DROP TRIGGER ws_refuse ON pdb_mapped_change_log');
ok($node->poll_query_until('postgres', 'SELECT (' . logged(3) . ') > 0'),
   'a change whose log row failed is logged when the worker starts again');

# 2. The worker is ended while its change log row waits on a lock, after the
# changes were read.
my $lock = $node->background_psql('postgres');
$lock->query_safe('BEGIN');
$lock->query_safe('LOCK TABLE pdb_mapped_graph_owner IN SHARE MODE');
$lock->query_safe('LOCK TABLE pdb_mapped_change_log IN SHARE MODE');
my $pid = worker_pid();
$node->safe_psql('postgres', q{INSERT INTO public.ws_item VALUES (4, 'd')});
$node->poll_query_until('postgres',
    "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = $pid")
  or die 'the worker did not wait for the lock';
$node->safe_psql('postgres', "SELECT pg_terminate_backend($pid)");
ok($node->poll_query_until('postgres',
       "SELECT count(*) = 0 FROM pg_stat_activity WHERE pid = $pid"),
   'the worker ends while it waits for a lock');
$lock->query_safe('COMMIT');
ok($node->poll_query_until('postgres', 'SELECT (' . logged(4) . ') > 0'),
   'the change it had read is logged when it starts again');

# 3. A record flushed in part.  The open transaction writes no commit, so
# nothing asks for its last page.
$pid = worker_pid();
my $offset3 = -s $node->logfile;
$lock->query_safe('BEGIN');
$lock->query_safe(q{SELECT pg_logical_emit_message(false, 'ws', repeat('a', 50000))});
$node->poll_query_until('postgres',
    q{SELECT pg_current_wal_flush_lsn() < pg_current_wal_insert_lsn()
             AND pg_walfile_name_offset(pg_current_wal_flush_lsn()) IS NOT NULL});
my $half = $node->safe_psql('postgres', 'SELECT pg_current_wal_flush_lsn()');
sleep 1;
is($node->safe_psql('postgres',
       "SELECT pg_current_wal_flush_lsn() = '$half' AND ($slot_at) < '$half'"),
   't', 'the last record is flushed in part and the worker waits for the rest');
$node->safe_psql('postgres', "SELECT pg_terminate_backend($pid)");
ok($node->poll_query_until('postgres',
       "SELECT count(*) = 0 FROM pg_stat_activity WHERE pid = $pid"),
   'the worker ends while it waits for the rest of a WAL record');
$lock->quit;

# 4. The server stops with the worker running, and every change is there.
$node->safe_psql('postgres', q{INSERT INTO public.ws_item VALUES (5, 'e')});
worker_pid();
$node->stop('fast');
$node->start;
ok($node->poll_query_until('postgres', 'SELECT (' . logged(5) . ') > 0'),
   'a change made just before a shutdown is logged after it');

$node->stop;
done_testing();
