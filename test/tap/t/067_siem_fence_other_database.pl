# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use File::Basename;
use File::Spec;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# Another database's short transactions never hold back SIEM delivery.
#
# pdb_siem_pending_batch ships audit rows up to the endpoint's fence once no
# transaction of this database with a lower id is still running.  The check,
# pdb_siem_fence_blockers, lists the running transactions of its snapshot and
# matches each to pg_stat_activity to leave out other databases'.  One that
# ends between the snapshot and that read is matched to nothing, and it is
# listed, since its rows may not be visible yet.  So while another database
# commits short transactions, a pull now and then found such a transaction
# in its way and returned no batch, though nothing of its own database was
# running.  The pull asks about the unmatched ones again in a statement of
# its own, without the view: one that ended is no longer running in the new
# snapshot, and any transaction of this database below the fence was already
# running, and judged, at the first.
#
# The same mismatch has a form that can be set up exactly: a transaction keeps
# its first read of pg_stat_activity until it ends, so the blocker list reads
# the view fresh.  The first check below sets that up through the pull.
#
# Then many sessions commit one-row transactions in a second database while
# a worker, holding only EXECUTE on the pull, registers an endpoint, writes
# one audit row and pulls twice (the first pull takes the fence, the second
# ships), many times over.  Every second pull returns its row.  The sessions
# are many because the mismatch needs the pull to be slow between its
# snapshot and its read of the view: with a few, a pull that asked the view
# a second time lost that race too rarely for these rounds to show it.
#
# A cluster of its own: the churn must not load other tests, and their
# transactions must not decide this one.  It needs the enterprise extension
# and is skipped where it is not installed.
# ============================================================================

my $rounds = 1500;
my $churn_sessions = 24;

my $node = PostgreSQL::Test::Cluster->new('siem_fence_other_database');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "max_connections = 40");
$node->start;

my $has_enterprise = $node->safe_psql('postgres',
    "SELECT count(*) FROM pg_available_extensions WHERE name = 'plexaridb_enterprise'");
if ($has_enterprise ne '1')
{
    $node->stop;
    plan skip_all => 'plexaridb_enterprise is not installed';
}

# The audited database: the core extension, the core audit module from the
# source tree (as the runtime module loader loads it), then the enterprise
# extension and a worker role with only the pull.
$node->safe_psql('postgres', 'CREATE DATABASE siem');
$node->safe_psql('siem', 'CREATE EXTENSION plexaridb');
$node->safe_psql('siem', 'ALTER DATABASE siem SET search_path = plexaridb, public');
my $root = File::Spec->rel2abs(dirname(__FILE__) . '/../../..');
$node->safe_psql('siem', 'SELECT plexaridb.pdb_audit_log_create()');
$node->safe_psql('siem', 'CREATE EXTENSION plexaridb_enterprise');
$node->safe_psql('siem', q{
    CREATE ROLE siem_worker;
    GRANT USAGE ON SCHEMA plexaridb TO siem_worker;
    GRANT EXECUTE ON FUNCTION pdb_siem_pending_batch(text, integer) TO siem_worker;
});

# The other database: a procedure that commits one-row transactions until
# told to stop.
$node->safe_psql('postgres', 'CREATE DATABASE churn');
$node->safe_psql('churn', q{
    CREATE TABLE t (x int);
    CREATE TABLE stop_flag (stop boolean);
    INSERT INTO stop_flag VALUES (false);
    CREATE PROCEDURE churn() LANGUAGE plpgsql AS $$
    BEGIN
        LOOP
            INSERT INTO t VALUES (1);
            COMMIT;
            EXIT WHEN (SELECT stop FROM stop_flag);
        END LOOP;
    END $$;
});

# A transaction keeps its first read of pg_stat_activity until it ends.  The
# worker's transaction reads the view; another database's transaction begins;
# another connection takes the fence (above that transaction's id); the
# worker's next pull, in its first transaction still, finds that transaction
# in its snapshot and, without a fresh read of the view, in no row: it held
# the fence and shipped nothing.
my $reader = $node->background_psql('siem');
my $other = $node->background_psql('churn');
$node->safe_psql('siem', q{
    SELECT pdb_siem_register_endpoint('primed', 'webhook', 'https://example.test/e',
                                      '{}'::jsonb, true);
    INSERT INTO pdb_audit_log (operation, table_name, row_id, new_data, source, changed_by)
    VALUES ('INSERT', 'pdb_nodes', '1', '{}', 'tap067', 'tap067');});
$reader->query_safe('SET SESSION AUTHORIZATION siem_worker');
$reader->query_safe('BEGIN');
$reader->query_safe('SELECT count(*) FROM pg_stat_activity');
$other->query_safe('BEGIN');
$other->query_safe('INSERT INTO t VALUES (1)');
$node->safe_psql('siem', q{
    SET SESSION AUTHORIZATION siem_worker;
    SELECT count(*) FROM pdb_siem_pending_batch('primed', 10);});
is($reader->query_safe(
       "SELECT coalesce(sum(event_count), 0) FROM pdb_siem_pending_batch('primed', 10)"),
   '1', "a pull after an earlier read of the view ships past another database's transaction");
$reader->query_safe('COMMIT');
$other->query_safe('COMMIT');
$reader->quit;
$other->quit;

my @churn;
for my $i (1 .. $churn_sessions)
{
    my $s = $node->background_psql('churn');
    $s->query_until(qr/churning/, "\\echo churning\nCALL churn();\n");
    push @churn, $s;
}

# The rounds, in one session, each statement its own transaction.
my $siem = $node->background_psql('siem');
my $empty = 0;
my @empty_rounds;
for my $i (1 .. $rounds)
{
    $siem->query_safe(qq{
        SELECT pdb_siem_register_endpoint('e$i', 'webhook', 'https://example.test/e',
                                          '{}'::jsonb, true) IS NOT NULL});
    $siem->query_safe(q{
        INSERT INTO pdb_audit_log (operation, table_name, row_id, new_data, source, changed_by)
        VALUES ('INSERT', 'pdb_nodes', '1', '{}', 'tap067', 'tap067')});
    $siem->query_safe('SET SESSION AUTHORIZATION siem_worker');
    $siem->query_safe("SELECT count(*) FROM pdb_siem_pending_batch('e$i', 10)");
    my $shipped = $siem->query_safe(
        "SELECT coalesce(sum(event_count), 0) FROM pdb_siem_pending_batch('e$i', 10)");
    $siem->query_safe('RESET SESSION AUTHORIZATION');
    if ($shipped ne '1')
    {
        $empty++;
        push @empty_rounds, $i;
    }
}
$siem->quit;

$node->safe_psql('churn', 'UPDATE stop_flag SET stop = true');
$_->quit for @churn;
my $churned = $node->safe_psql('churn', 'SELECT count(*) FROM t');
cmp_ok($churned, '>', $rounds, "the other database committed $churned transactions meanwhile");

is($empty, 0, "every one of $rounds second pulls shipped its row")
  or diag("empty in rounds: @empty_rounds");

$node->stop;
done_testing();
