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
# The WAL apply worker passes over no change that a graph still needs.
#
# The worker reads committed changes from its replication slot, logs those of
# registered tables, moves the slot past all of them and refreshes the graphs
# from the tables.  Two transactions can be out of its sight when it does:
#
#   - one that is registering a table or a relationship.  It has read the
#     table already, so a change committed since is in neither its copy nor,
#     if the worker passes over it, the change log;
#   - one whose commit is in the WAL and which other sessions do not see yet,
#     because it waits for a synchronous standby.  A refresh that takes its
#     change from the log reads the row as it was before.
#
# In both the worker must leave the changes in the slot for later, and take
# them when it can, also while further commits wait.
#
# This runs in TAP because the worker needs wal_level = logical and
# plexaridb.wal_apply_enabled at server start.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('apply_registration');
$node->init(allows_streaming => 'logical');
$node->append_conf('postgresql.conf', q{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_janitor_enabled = off
autovacuum = off
synchronous_commit = local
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
    CREATE TABLE public.team (id int PRIMARY KEY, name text);
    CREATE TABLE public.player (id int PRIMARY KEY, name text, team_id int);
    INSERT INTO public.team VALUES (1, 'red'), (2, 'blue');
    INSERT INTO public.player VALUES (1, 'a', 1), (2, 'b', 1);
});
$node->append_conf('postgresql.conf', q{
plexaridb.wal_apply_enabled = on
plexaridb.wal_apply_auto_refresh = on
plexaridb.wal_apply_auto_rebuild_csr = off
plexaridb.wal_apply_idle_interval_ms = 20
});
$node->restart;
$node->poll_query_until('postgres', q{SELECT count(*) = 1 FROM pg_replication_slots
     WHERE slot_name = 'pdb_apply_postgres' AND confirmed_flush_lsn IS NOT NULL})
  or die 'the worker did not create its slot';

# 0. With no graph registered the worker needs nothing from the slot, and a
# slot that stayed would retain the server's WAL without limit.
$node->safe_psql('postgres', "INSERT INTO public.team VALUES (3, 'green')");
my $lsn = $node->safe_psql('postgres', 'SELECT pg_current_wal_lsn()');
ok($node->poll_query_until('postgres', "SELECT confirmed_flush_lsn >= '$lsn'
     FROM pg_replication_slots WHERE slot_name = 'pdb_apply_postgres'"),
   'the slot moves on while no graph is registered');
$node->safe_psql('postgres',
    q{SELECT * FROM pdb_mapped_graph_create('g', 'public.team', ARRAY['id'])});

# Commits a change to a registered table and waits until the graph has it, so
# that the worker has also passed every change committed before.
my $marks = 0;
sub worker_caught_up
{
    my $name = 'mark' . ++$marks;
    $node->safe_psql('postgres', "UPDATE public.team SET name = '$name' WHERE id = 2");
    return $node->poll_query_until('postgres',
        "SELECT count(*) = 1 FROM pdb_nodes WHERE properties->>'name' = '$name'");
}

my $players = q{SELECT string_agg(properties->>'name', ',' ORDER BY properties->>'name')
                  FROM pdb_nodes WHERE node_type = 'Player'};
my $teams = q{SELECT string_agg(t.properties->>'name', ',' ORDER BY p.properties->>'name')
                FROM pdb_edges e JOIN pdb_nodes p ON p.node_id = e.from_node
                JOIN pdb_nodes t ON t.node_id = e.to_node WHERE e.edge_type = 'PLAYS_FOR'};

ok(worker_caught_up(), 'the worker follows the graph');

# 1. A second table is registered while its rows change.
my $reg = $node->background_psql('postgres');
$reg->query_safe('BEGIN');
$reg->query_safe(q{SELECT * FROM pdb_mapped_graph_create('g', 'public.player', ARRAY['id'])});
$node->safe_psql('postgres', q{
    INSERT INTO public.player VALUES (3, 'c', 1);
    UPDATE public.player SET name = 'a2' WHERE id = 1;
    DELETE FROM public.player WHERE id = 2;
});
sleep 1;    # some forty drains, at 20 ms each
$reg->query_safe('COMMIT');
ok(worker_caught_up(), 'the worker goes on after the registration');
is($node->safe_psql('postgres', $players), 'a2,c',
   'changes made while a further table is being registered reach the graph');

# 2. A relationship is registered while its foreign key changes.
$reg->query_safe('BEGIN');
$reg->query_safe(q{SELECT pdb_mapped_graph_add_relation('g', 'public.player',
                          ARRAY['team_id'], 'public.team', 'PLAYS_FOR')});
$node->safe_psql('postgres', 'UPDATE public.player SET team_id = 2 WHERE id = 3');
sleep 1;
$reg->query_safe('COMMIT');
ok(worker_caught_up(), 'the worker goes on after the relationship');
is($node->safe_psql('postgres', $teams), "red,mark$marks",
   'a foreign key changed while its relationship is being registered reaches the graph');

# A transaction that has dropped a table of no graph's holds nothing up.
$reg->query_safe('BEGIN');
$reg->query_safe('CREATE TEMP TABLE other (a int); DROP TABLE other');
ok(worker_caught_up(), 'the worker does not wait for a drop that concerns no graph');
$reg->query_safe('COMMIT');
$reg->quit;

# A worker ended between a drain and its refresh: the change is in the log and
# the slot is past it, and no further change comes to that graph.
my $hold = $node->background_psql('postgres');
$hold->query_safe('BEGIN');
$hold->query_safe('SELECT 1 FROM pdb_mapped_refresh_state FOR UPDATE');
my $worker = q{SELECT pid FROM pg_stat_activity WHERE backend_type LIKE 'pdb_wal_apply%'};
my $worker_pid = $node->safe_psql('postgres', $worker);
$node->safe_psql('postgres', "UPDATE public.team SET name = 'late' WHERE id = 3");
$node->poll_query_until('postgres',
    "SELECT wait_event_type = 'Lock' FROM pg_stat_activity WHERE pid = $worker_pid")
  or die 'the refresh does not wait';
$node->safe_psql('postgres', "SELECT pg_terminate_backend($worker_pid)");
$node->poll_query_until('postgres',
    "SELECT count(*) = 0 FROM pg_stat_activity WHERE pid = $worker_pid") or die 'still there';
$hold->query_safe('COMMIT');
$hold->quit;
ok($node->poll_query_until('postgres',
       "SELECT count(*) = 1 FROM pdb_nodes WHERE properties->>'name' = 'late'"),
   'a change whose refresh was cut off reaches the graph when the worker starts again');

# 3. A commit that waits for a synchronous standby.  The worker's own commits
# do not wait (synchronous_commit = local), so it reads the change while no
# other session sees it.
$node->append_conf('postgresql.conf', "synchronous_standby_names = 'absent'");
$node->reload;
$node->poll_query_until('postgres',
    q{SELECT current_setting('synchronous_standby_names') = 'absent'}) or die 'no reload';
# A session whose UPDATE has committed in the WAL and waits.
sub waiting_update
{
    my ($sql) = @_;
    my $w = $node->background_psql('postgres', on_error_stop => 0);
    $w->query_safe('SET synchronous_commit = on');
    my $pid = $w->query_safe('SELECT pg_backend_pid()');
    $w->query_until(qr/sent/, "\\echo sent\n$sql;\n");
    $node->poll_query_until('postgres',
        "SELECT wait_event = 'SyncRep' FROM pg_stat_activity WHERE pid = $pid")
      or die 'the commit does not wait for the standby';
    return ($w, $pid);
}
my ($first, $first_pid) =
  waiting_update("UPDATE public.player SET name = 'c2' WHERE id = 3");
sleep 1;
is($node->safe_psql('postgres', 'SELECT name FROM public.player WHERE id = 3'), 'c',
   'other sessions do not see the waiting commit');
# A second commit waits when the first is let go.  A cancel ends the wait, and
# the transaction stays committed.
my ($second, $second_pid) =
  waiting_update("UPDATE public.player SET name = 'a3' WHERE id = 1");
sleep 1;
$node->safe_psql('postgres', "SELECT pg_cancel_backend($first_pid)");
ok($node->poll_query_until('postgres', "SELECT ($players) = 'a2,c2'"),
   'the change of a commit that waited reaches the graph while another waits');
$node->safe_psql('postgres', "SELECT pg_cancel_backend($second_pid)");
ok(worker_caught_up(), 'the worker goes on after the waits');
is($node->safe_psql('postgres', $players), 'a3,c2', 'and so does the other');
$_->quit for $first, $second;

# Every pass of the worker starts and stops the decoder.
unlike(PostgreSQL::Test::Utils::slurp_file($node->logfile), qr/LOG:\s+pdb_logical_decoder: (?:startup|shutdown)/,
    'the decoder adds no line to the server log');

$node->stop;
done_testing();
