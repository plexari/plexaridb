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
use Time::HiRes qw(usleep);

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

sub logged
{
    my ($pk) = @_;
    return "SELECT count(*) FROM pdb_mapped_change_log WHERE source_pk = '$pk'";
}
# Whether a process is gone within 3 s: a worker that only outlasts its wait
# must not pass.
sub ends_soon
{
    my ($pid) = @_;
    for (1 .. 30)
    {
        return 1 if $node->safe_psql('postgres',
            "SELECT count(*) FROM pg_stat_activity WHERE pid = $pid") eq '0';
        usleep(100_000);
    }
    return 0;
}
sub worker_pid
{
    $node->poll_query_until('postgres',
        q{SELECT count(*) = 1 FROM pg_stat_activity WHERE backend_type LIKE 'pdb_wal_apply%'})
      or die 'no worker';
    return $node->safe_psql('postgres',
        q{SELECT pid FROM pg_stat_activity WHERE backend_type LIKE 'pdb_wal_apply%'});
}

# 0. The first graph is registered in a transaction still open when a change
# to its table commits.  The worker sees no registration yet and must leave
# the change in the slot.
my $lock = $node->background_psql('postgres');
$lock->query_safe('BEGIN');
$lock->query_safe(q{SELECT * FROM pdb_mapped_graph_auto_register('ws', ARRAY['public'])});
$node->safe_psql('postgres', q{INSERT INTO public.ws_item VALUES (2, 'b')});
sleep 1;    # some forty drains, at 20 ms each
$lock->query_safe('COMMIT');
ok($node->poll_query_until('postgres', 'SELECT (' . logged(2) . ') > 0'),
   'a change made while the first graph is being registered is logged');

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

# 2. The worker is ended between reading the changes and committing their
# change log rows: a trigger on the log holds it there.
$node->safe_psql('postgres', q{
    CREATE FUNCTION public.ws_hold() RETURNS trigger LANGUAGE plpgsql AS
        $$ BEGIN PERFORM pg_advisory_xact_lock(89); RETURN NEW; END $$;
    CREATE TRIGGER ws_hold BEFORE INSERT ON pdb_mapped_change_log
        FOR EACH ROW WHEN (NEW.source_pk = '4') EXECUTE FUNCTION public.ws_hold();
});
$lock->query_safe('SELECT pg_advisory_lock(89)');
my $pid = worker_pid();
$node->safe_psql('postgres', q{INSERT INTO public.ws_item VALUES (4, 'd')});
$node->poll_query_until('postgres',
    "SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $pid")
  or die 'the worker did not reach the log';
$node->safe_psql('postgres', "SELECT pg_terminate_backend($pid)");
ok(ends_soon($pid), 'the worker ends while it writes the change log');
$lock->query_safe('SELECT pg_advisory_unlock(89)');
ok($node->poll_query_until('postgres', 'SELECT (' . logged(4) . ') > 0'),
   'the change it had read is logged when it starts again');

# 3. A record flushed in part.  The open transaction writes no commit, so
# nothing asks for its last page until the background writer next logs the
# running transactions, 15 s after the last time.  If that comes just now, the
# record is complete and another is tried.
$lock->query_safe('BEGIN');
my $waits = 0;
for my $try (1 .. 5)
{
    $pid = worker_pid();
    my $before = $node->safe_psql('postgres', 'SELECT pg_current_wal_insert_lsn()');
    $lock->query_safe(q{SELECT pg_logical_emit_message(false, 'ws', repeat('a', 50000))});
    $node->poll_query_until('postgres', "SELECT pg_current_wal_flush_lsn() > '$before'");
    # The worker holds the slot only while it reads it: held in every one of
    # these looks, it is waiting there.
    $waits = 1;
    for (1 .. 10)
    {
        usleep(50_000);
        $waits = 0 if $node->safe_psql('postgres',
            "SELECT count(*) FROM pg_replication_slots
              WHERE active_pid = $pid AND pg_current_wal_flush_lsn() < pg_current_wal_insert_lsn()")
          ne '1';
    }
    last if $waits;
}
ok($waits, 'the worker waits for the rest of a WAL record');
$node->safe_psql('postgres', "SELECT pg_terminate_backend($pid)");
ok(ends_soon($pid), 'the worker ends in that wait');
$lock->quit;

# 4. Across an ordinary shutdown no change is lost.
$node->safe_psql('postgres', q{INSERT INTO public.ws_item VALUES (5, 'e')});
$node->stop('fast');
$node->start;
ok($node->poll_query_until('postgres', 'SELECT (' . logged(5) . ') > 0'),
   'a change made just before a shutdown is logged');

$node->stop;
done_testing();
