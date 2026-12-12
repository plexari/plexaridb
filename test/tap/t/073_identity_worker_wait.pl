# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A database copied from a template gives its graph store an identity of
# its own on first use, through a background worker.  When every worker
# slot is taken, the first write waits for one to free, up to
# plexaridb.identity_worker_wait, instead of failing at once:
#
#   - it waits, shown as wait event type Extension, and completes once the
#     slots free;
#   - a statement_timeout ends the wait;
#   - past the bound it fails with the old error, and the detail says how
#     long it waited; at 0 it fails at once.
#
# The slots are held by a parallel scan whose workers sleep: with
# max_worker_processes = 4, its Gather asks for more workers than there
# are slots and takes every free one.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('identity_worker_wait');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_janitor_enabled = off
autovacuum = off
max_worker_processes = 4
max_parallel_workers = 8
max_parallel_workers_per_gather = 8
});
$node->start;

# A template holding the extension and no graph (a copy of a template's
# graph is refused); every copy of it starts with the template's identity
# row.
$node->safe_psql('postgres', 'CREATE DATABASE tmpl_iww');
$node->safe_psql('tmpl_iww', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', q{
    CREATE TABLE hold_slots AS SELECT g FROM generate_series(1, 100000) g;
    ALTER TABLE hold_slots SET (parallel_workers = 8);
    CREATE FUNCTION slow_row() RETURNS boolean LANGUAGE sql PARALLEL SAFE
        AS 'SELECT pg_sleep(0.05) IS NOT NULL';
});

# Start the parallel scan in a session of its own and wait until its
# workers run, which is after its leader registered every one it could.
# Returns the session and its backend pid.
sub take_slots
{
    my $h = $node->background_psql('postgres', on_error_stop => 0);
    my $pid = $h->query_safe('SELECT pg_backend_pid()');
    $h->query_until(qr/start/, q{
        SET parallel_setup_cost = 0;
        SET parallel_tuple_cost = 0;
        SET min_parallel_table_scan_size = 0;
        \echo start
        SELECT count(*) FROM hold_slots WHERE slow_row();
    });
    $node->poll_query_until('postgres',
        "SELECT count(*) > 0 FROM pg_stat_activity
          WHERE backend_type = 'parallel worker' AND leader_pid = $pid")
      or die 'the parallel scan never started its workers';
    return ($h, $pid);
}

# Cancel the scan and wait until its workers have left their slots.
sub free_slots
{
    my ($h, $pid) = @_;
    $node->safe_psql('postgres', "SELECT pg_cancel_backend($pid)");
    $node->poll_query_until('postgres',
        "SELECT count(*) = 0 FROM pg_stat_activity WHERE backend_type = 'parallel worker'")
      or die 'the parallel workers never left';
    $h->quit;
}

sub copy_of_template
{
    my ($db) = @_;
    $node->safe_psql('postgres', "CREATE DATABASE $db TEMPLATE tmpl_iww");
    return $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = '$db'");
}

my $insert = q{INSERT INTO plexaridb.pdb_nodes (node_id, node_type, node_labels, properties)
               VALUES (2, 'IwwNode', ARRAY['IwwNode'], '{}')};

# ===================================================================
# The first write waits for a slot and completes once one frees
# ===================================================================
{
    my $oid = copy_of_template('iww_waits');
    my ($h, $hpid) = take_slots();
    my $c = $node->background_psql('iww_waits', on_error_stop => 0);
    my $cpid = $c->query_safe('SELECT pg_backend_pid()');
    $c->query_until(qr/start/, "\\echo start\n$insert;\n");
    ok($node->poll_query_until('postgres',
        "SELECT wait_event_type = 'Extension' FROM pg_stat_activity WHERE pid = $cpid"),
        'the first write waits for a worker slot, as wait event type Extension');
    free_slots($h, $hpid);
    ok($node->poll_query_until('postgres',
        "SELECT state = 'idle' FROM pg_stat_activity WHERE pid = $cpid"),
        'the first write completes once a slot frees');
    $c->quit;
    is($node->safe_psql('iww_waits', 'SELECT db_oid FROM plexaridb.pdb_store_identity'),
        $oid, 'the copy has an identity of its own');
    is($node->safe_psql('iww_waits', 'SELECT count(*) FROM plexaridb.pdb_nodes'),
        '1', 'the waiting write landed');
    ok($node->log_contains('waits for a free worker slot to give it its identity'),
        'the first failed start is logged');
}

# ===================================================================
# A statement_timeout ends the wait
# ===================================================================
{
    copy_of_template('iww_timeout');
    my ($h, $hpid) = take_slots();
    my ($ret, $out, $err) = $node->psql('iww_timeout',
        "SET statement_timeout = '500ms'; $insert");
    free_slots($h, $hpid);
    isnt($ret, 0, 'the write under a statement_timeout fails');
    like($err, qr/canceling statement due to statement timeout/,
        'the statement_timeout cancels the wait');
}

# ===================================================================
# Past the bound, and at 0, the write fails with the old error
# ===================================================================
{
    copy_of_template('iww_bound');
    my ($h, $hpid) = take_slots();
    my ($ret, $out, $err) = $node->psql('iww_bound',
        "SET plexaridb.identity_worker_wait = '1s'; $insert");
    isnt($ret, 0, 'the write fails past the bound');
    like($err, qr/could not start a worker to give the graph store of database "iww_bound" its identity/,
        'past the bound: the old error');
    like($err, qr/Waited (\d+) ms for a free worker slot/, 'past the bound: the detail says how long it waited');
    my ($waited) = $err =~ /Waited (\d+) ms/;
    cmp_ok($waited // 0, '>=', 1000, 'past the bound: it waited the bound');
    like($err, qr/HINT:  Raise max_worker_processes, or retry when a worker is free\./,
        'past the bound: the hint is unchanged');

    ($ret, $out, $err) = $node->psql('iww_bound',
        "SET plexaridb.identity_worker_wait = 0; $insert");
    isnt($ret, 0, 'at 0 the write fails');
    like($err, qr/Waited 0 ms for a free worker slot/, 'at 0 it fails at once');
    free_slots($h, $hpid);

    is($node->safe_psql('iww_bound', "$insert; SELECT count(*) FROM plexaridb.pdb_nodes"),
        '1', 'with a slot free the write succeeds');
}

$node->stop;
done_testing();
