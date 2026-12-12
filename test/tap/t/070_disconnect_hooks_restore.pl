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
use File::Temp qw(tempdir);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# Disconnect hooks and rate limits across pg_dump and pg_upgrade.
#
# Their tables belong to the extension and are marked for pg_dump
# (sql/dump_manifest.toml), which therefore writes their rows.  Both name a
# role by identifier (regrole).  pg_dump
# writes a live role's identifier as its name, which a restore reads back
# by name; it writes a dropped role's as a bare number, which a restore
# accepts and which may name another role in the target cluster.
#
# A disconnect hook is SQL that runs as its role, so it is also stamped
# with the system identifier of the cluster it was registered in and runs
# only there.  A hook restored into another cluster, or carried there by
# pg_upgrade (which gives the new cluster its own identifier), runs for no
# one, even where its bare number names another role, and the end of a
# session sweeps it.  Restored into the same cluster, a live role's hook
# runs.
#
# A rate limit is a restriction, so it carries no stamp: a restored or
# upgraded limit still applies to its role.
#
# PDB_UPGRADE_OLD and PDB_UPGRADE_NEW name the two installations for the
# upgrade, as in 046_pg_upgrade_store.pl; both default to the one on PATH.
# ============================================================================

my $old_path = $ENV{PDB_UPGRADE_OLD};
my $new_path = $ENV{PDB_UPGRADE_NEW};
my %old_opt = $old_path ? (install_path => $old_path) : ();
my %new_opt = $new_path ? (install_path => $new_path) : ();

my $conf = qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
};

# The roles, the extension, a hook for a live role and one
# for a role dropped afterwards, and a rate limit.  Hooks write the role
# they run as into a log table.
sub populate
{
    my ($node, $db) = @_;
    $node->safe_psql('postgres', q{
        CREATE ROLE tap_filler1; CREATE ROLE tap_grp;
        CREATE ROLE tap_live IN ROLE tap_grp; CREATE ROLE tap_gone IN ROLE tap_grp;
        CREATE ROLE tap_other IN ROLE tap_grp;
    });
    $node->safe_psql($db, 'CREATE EXTENSION plexaridb');
    $node->safe_psql($db, q{
        CREATE TABLE public.tap_hook_log (who name);
        GRANT INSERT ON public.tap_hook_log TO tap_grp;
        GRANT USAGE ON SCHEMA plexaridb TO tap_grp;
        GRANT SELECT ON plexaridb.pdb_disconnect_queries TO tap_grp;
        INSERT INTO plexaridb.pdb_disconnect_queries (session_id, query_text, registered_by)
        VALUES ('s1', 'INSERT INTO public.tap_hook_log VALUES (current_user)', 'tap_live'),
               ('s1', 'INSERT INTO public.tap_hook_log VALUES (current_user)', 'tap_gone');
        SELECT plexaridb.pdb_set_rate_limit('tap_live', 3, 600);
    });
    my $gone = $node->safe_psql('postgres', "SELECT oid FROM pg_roles WHERE rolname = 'tap_gone'");
    # Dropped with no session ended after it, so its hook is still there.
    $node->safe_psql('postgres', 'DROP ROLE tap_gone');
    return $gone;
}

# The number of hooks a role's session runs at its end.
sub runs
{
    my ($node, $db, $role) = @_;
    return $node->safe_psql($db, qq{
        SET ROLE $role;
        SELECT plexaridb._pdb_session_disconnect('s1');
    });
}

# The limit the rate check finds for the live role.
my $limit = q{SELECT plexaridb.pdb_check_rate_limit('tap_live') ->> 'max_count'};
# Hooks whose role identifier names no role.
my $dangling = q{
    SELECT count(*) FROM plexaridb.pdb_disconnect_queries d
     WHERE NOT EXISTS (SELECT 1 FROM pg_roles r WHERE r.oid = d.registered_by::oid)};
my $forget = q{SELECT plexaridb._pdb_session_forget('none')};

my $node = PostgreSQL::Test::Cluster->new('hooks_restore', %new_opt);
$node->init(extra => ['--data-checksums']);
$node->append_conf('postgresql.conf', $conf);
$node->start;

$node->safe_psql('postgres', 'CREATE DATABASE src');
my $gone = populate($node, 'src');
is(runs($node, 'src', 'tap_live'), '1', 'the source runs the live role\'s hook');
is($node->safe_psql('src', $dangling), '1', 'and still holds the dropped role\'s');

my $dir = tempdir(CLEANUP => 1);
$node->command_ok(['pg_dump', '-d', $node->connstr('src'), '-f', "$dir/src.sql"],
                  'pg_dump of a database with hooks and a rate limit');

# Each restore runs the whole dump and goes on past errors; the test reads
# the rows it restores.
sub restore
{
    my ($cluster, $file) = @_;
    $cluster->psql('dst', undef, on_error_stop => 0, extra_params => ['-f', $file]);
    return;
}

# The same cluster: the stamp matches, the live role's hook comes back by
# name and runs, and the dropped role's number names no role.
$node->safe_psql('postgres', 'CREATE DATABASE dst');
restore($node, "$dir/src.sql");
is(runs($node, 'dst', 'tap_live'), '1', 'restored in its own cluster, a live role\'s hook runs');
is($node->safe_psql('dst', $dangling), '1', 'the dropped role\'s hook comes back naming no role');
is($node->safe_psql('dst', $limit), '3', 'the restored rate limit applies');
$node->safe_psql('dst', $forget);
is($node->safe_psql('dst', $dangling), '0', 'the end of a session sweeps the dropped role\'s hook');
is($node->safe_psql('dst', 'SELECT count(*) FROM plexaridb.pdb_disconnect_queries'), '1',
   'and keeps the live role\'s');
$node->stop;

# Another cluster, where the dropped role's number belongs to another role.
# Its roles are made in another order, so the numbers differ; the dump is
# rewritten so that the dropped role's bare number is the number of
# tap_other there, as the dump would read if that cluster had given it the
# same number.
my $other = PostgreSQL::Test::Cluster->new('hooks_other', %new_opt);
$other->init(extra => ['--data-checksums']);
$other->append_conf('postgresql.conf', $conf);
$other->start;
$other->safe_psql('postgres', q{
    CREATE ROLE tap_grp; CREATE ROLE tap_other IN ROLE tap_grp;
    CREATE ROLE tap_filler1; CREATE ROLE tap_live IN ROLE tap_grp;
});
my $other_oid = $other->safe_psql('postgres', "SELECT oid FROM pg_roles WHERE rolname = 'tap_other'");
my $dump = slurp_file("$dir/src.sql");
my $copy_re = qr/(COPY plexaridb\.pdb_disconnect_queries .*?\n)(.*?)(\\\.\n)/s;
ok($dump =~ $copy_re, 'the dump holds the hooks');
my ($head, $orig, $tail) = ($1, $2, $3);
my $body = $orig;
my $n = ($body =~ s/\t\Q$gone\E\t/\t$other_oid\t/g);
is($n, 1, 'the dropped role\'s hook is written as its bare number');
substr($dump, index($dump, "$head$orig$tail"), length("$head$orig$tail")) = "$head$body$tail";
open(my $fh, '>', "$dir/other.sql") or die "other.sql: $!";
print $fh $dump;
close $fh;

$other->safe_psql('postgres', 'CREATE DATABASE dst');
restore($other, "$dir/other.sql");
is($other->safe_psql('dst', q{
       SELECT count(*) FROM plexaridb.pdb_disconnect_queries
        WHERE registered_by = 'tap_other'::regrole}),
   '1', 'the bare number binds the dropped role\'s hook to another role');
is(runs($other, 'dst', 'tap_other'), '0', 'which does not run it: the stamp is another cluster\'s');
is(runs($other, 'dst', 'tap_live'), '0', 'nor does a live role run its hook moved to another cluster');
is($other->safe_psql('dst', 'SELECT count(*) FROM public.tap_hook_log'), '1',
   'the log holds only the source\'s own run');
is($other->safe_psql('dst', $limit), '3', 'the rate limit applies in the other cluster');
# The stamp is the only barrier: stamped with this cluster's identifier,
# the hook bound to another role by its bare number runs as that role.
$other->safe_psql('dst', q{
    UPDATE plexaridb.pdb_disconnect_queries SET cluster_stamp = plexaridb._pdb_cluster_stamp()
     WHERE registered_by = 'tap_other'::regrole});
is(runs($other, 'dst', 'tap_other'), '1', 'once stamped here, the bare number runs as another role');
is($other->safe_psql('dst', q{SELECT count(*) FROM public.tap_hook_log WHERE who = 'tap_other'}), '1',
   'and writes as that role');
$other->safe_psql('dst', q{
    UPDATE plexaridb.pdb_disconnect_queries SET cluster_stamp = 0
     WHERE registered_by = 'tap_other'::regrole});
$other->safe_psql('dst', $forget);
is($other->safe_psql('dst', 'SELECT count(*) FROM plexaridb.pdb_disconnect_queries'), '0',
   'the end of a session sweeps every hook from another cluster');
$other->stop;

# pg_upgrade keeps role identifiers but gives the new cluster its own
# system identifier: the upgraded hooks run for no one, and the rate
# limit still applies.
my $old = PostgreSQL::Test::Cluster->new('hooks_old', %old_opt);
$old->init(extra => ['--data-checksums']);
$old->append_conf('postgresql.conf', $conf);
$old->start;
populate($old, 'postgres');
is(runs($old, 'postgres', 'tap_live'), '1', 'the old cluster runs the live role\'s hook');
my $before = $old->safe_psql('postgres', q{
    SELECT string_agg(registered_by::oid::text, ' ' ORDER BY 1)
      FROM plexaridb.pdb_disconnect_queries});
$old->stop;

my $new = PostgreSQL::Test::Cluster->new('hooks_new', %new_opt);
$new->init(extra => ['--data-checksums']);
$new->append_conf('postgresql.conf', $conf);
my $workdir = PostgreSQL::Test::Utils::tempdir;
chdir $workdir;
command_ok([ $new->config_data('--bindir') . '/pg_upgrade_plexaridb.sh',
             '-d', $old->data_dir, '-D', $new->data_dir,
             '-b', $old->config_data('--bindir'), '-B', $new->config_data('--bindir'),
             '-s', $new->host, '-p', $old->port, '-P', $new->port, '--no-sync', '--copy' ],
           'pg_upgrade_plexaridb.sh runs on a cluster with hooks and a rate limit');
$new->start;
is($new->safe_psql('postgres', q{
       SELECT string_agg(registered_by::oid::text, ' ' ORDER BY 1)
         FROM plexaridb.pdb_disconnect_queries}),
   $before, 'the upgraded cluster holds the hooks under the same role identifiers');
is(runs($new, 'postgres', 'tap_live'), '0', 'and runs none: the cluster is a new one');
is($new->safe_psql('postgres', $limit), '3', 'the rate limit applies after the upgrade');
$new->safe_psql('postgres', $forget);
is($new->safe_psql('postgres', 'SELECT count(*) FROM plexaridb.pdb_disconnect_queries'), '0',
   'the end of a session sweeps the upgraded hooks');
$new->stop;

done_testing();
