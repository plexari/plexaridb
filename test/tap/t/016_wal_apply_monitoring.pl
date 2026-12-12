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
# The WAL-retention alarm must actually see the slot.
#
# The worker creates its slot as `<prefix>_<database>`, so
# pdb_wal_apply_status() must look it up under that name, not the bare
# configured PREFIX.  Under the bare prefix the names never match on a
# healthy install: slot_exists reads false and slot_lag_bytes reads NULL.
#
# That is not cosmetic.  slot_lag IS the WAL-retention alarm: a replication
# slot whose consumer stops retains WAL indefinitely on a default install
# (max_slot_wal_keep_size = -1) until the disk fills and the server stops
# accepting writes.  With slot_lag_bytes NULL, pdb_wal_apply_health_check()
# grades that check `warn` forever and can never reach `fail` -- the check
# that exists to catch the one failure mode that takes a server down cannot
# fire.
#
# WHY TAP AND NOT pg_regress
#
# The discriminating assertion needs a REAL logical replication slot, which
# needs wal_level=logical, which the regression cluster does not run.  The
# pg_regress companion (plexaridb_wal_apply_monitoring) covers the name
# resolution and skips the slot half; this file covers what it cannot.
#
# Every assertion pins a VALUE.  "slot_exists is a boolean" and "the query
# returns a row" both pass on a lookup under the wrong name, which returns
# a row too -- with the wrong values in it.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('wal_apply_mon');
$node->init(allows_streaming => 'logical');
# The edge topology is store-backed: its writes need the shared delta pool
# and its recovery the WAL resource manager, both of which exist only
# when plexaridb is preloaded, as every deployment must.
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# Recent PostgreSQL gates output plugins behind an allowlist: a library not
# named in output_plugin_libraries is refused before it is opened, even when
# the pkglibdir alias is present.  The default is 'pgoutput, test_decoding'.
#
# NOT a major-version boundary -- it was backported into every live branch at
# once (14.24, 15.19, 16.15, 17.11, 18.6).
#
# So it must be set CONDITIONALLY.  An unrecognized parameter in
# postgresql.conf is FATAL, not ignored:
#
#     LOG:  unrecognized configuration parameter "output_plugin_libraries"
#     FATAL:  configuration file ... contains errors
#
# An unconditional append_conf therefore fails this test on
# every release predating the backport -- and fails it at startup, which reads
# as "the plugin is broken" rather than "this server has no allowlist".
# The shipped compose files set the same value.
#
# Probe first: start the cluster, ask whether the GUC exists, and only then
# write it.  ALTER SYSTEM would refuse an unknown GUC and append_conf would
# make the next start fatal, so asking the running server is the one order
# that works on both sides of the backport.
$node->start;
my $has_allowlist = $node->safe_psql('postgres',
    "SELECT count(*) FROM pg_settings WHERE name = 'output_plugin_libraries'");
if ($has_allowlist eq '1')
{
    $node->append_conf('postgresql.conf',
        "output_plugin_libraries = 'pgoutput, test_decoding, pdb_logical'");
    $node->restart;
}
else
{
    note("output_plugin_libraries absent on this server ("
       . $node->safe_psql('postgres', 'SHOW server_version')
       . ") -- predates the backport, no allowlist to satisfy");
}
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

is($node->safe_psql('postgres', 'SHOW wal_level'), 'logical',
   'cluster is logical, so a slot can actually be created');

# --- the resolved name is per-database, matching the C rule ----------------
my $expected = 'pdb_apply_postgres';
is($node->safe_psql('postgres', 'SELECT _pdb_wal_apply_slot_name()'),
   $expected,
   "slot name resolves to $expected, not the bare prefix");

is($node->safe_psql('postgres',
     'SELECT slot_name FROM pdb_wal_apply_status()'),
   $expected,
   'pdb_wal_apply_status() reports the same name the worker would create');

# --- the discriminating half: a real slot must be FOUND --------------------
#
# Created by hand rather than by the background worker: the worker needs
# wal_apply_enabled=on at postmaster start, and this test asserts the
# LOOKUP.
$node->safe_psql('postgres',
    "SELECT pg_create_logical_replication_slot('$expected', 'pdb_logical')");

is($node->safe_psql('postgres',
     'SELECT slot_exists FROM pdb_wal_apply_status()'),
   't',
   'a slot under the resolved name is FOUND (reads false on the defect)');

isnt($node->safe_psql('postgres',
       'SELECT slot_lag_bytes IS NULL FROM pdb_wal_apply_status()'),
     't',
     'slot_lag_bytes is non-NULL — the retention alarm has a value to grade');

# --- the alarm reaches a verdict other than warn ---------------------------
#
# With a NULL lag this check would grade `warn` forever.  With a real value
# on a freshly created slot it grades `ok`, which proves the grading path is
# reachable at all.
is($node->safe_psql('postgres',
     "SELECT status FROM pdb_wal_apply_health_check() WHERE check_name='slot_lag'"),
   'ok',
   'slot_lag grades ok on a live slot, so the alarm is no longer stuck at warn');

is($node->safe_psql('postgres',
     "SELECT status FROM pdb_wal_apply_health_check() WHERE check_name='slot_exists'"),
   'ok',
   'slot_exists grades ok on a live slot');

# --- and it still reports honestly when the slot is gone -------------------
#
# Without this the assertions above could hold while the function returned
# `ok` unconditionally.
$node->safe_psql('postgres', "SELECT pg_drop_replication_slot('$expected')");

is($node->safe_psql('postgres',
     'SELECT slot_exists FROM pdb_wal_apply_status()'),
   'f',
   'slot_exists reports false once the slot is dropped — not hardcoded ok');

isnt($node->safe_psql('postgres',
       "SELECT status FROM pdb_wal_apply_health_check() WHERE check_name='slot_exists'"),
     'ok',
     'health_check degrades when the slot really is missing');

$node->stop;
done_testing();
