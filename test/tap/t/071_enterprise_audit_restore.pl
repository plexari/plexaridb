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
# The audit log and its hash chain across pg_dump and a restore.
#
# The audit log (pdb_audit_log, which pdb_audit_log_create() creates)
# belongs to no extension; the enterprise extension adds the chain columns,
# two indexes and the chain trigger to it through
# pdb_audit_integrity_attach, and keeps the chain's state (the per-shard
# heads, the configuration, the seals and the reset record) in tables it
# marks for pg_dump.  A restore runs CREATE EXTENSION before the dump
# creates the log, so the install finds no table and only warns; the dump
# then brings the table, its partitions and its rows, and creates the
# trigger after the rows are in, so the rows keep the hashes they had.
#
# Each restore here runs with ON_ERROR_STOP and must report no error.  The
# restored database then holds the same rows, hashes, heads and seals; the
# chain verifies; an insert after the restore links to the tip the source
# had; and an emergency-access marker left open is still reported open.
# A database where the enterprise extension came before the audit module
# warns at install, and the attach counts the rows written before it.
# A second database has its audit log owned by a role that is not a
# superuser: the restore keeps that owner, and the owner, refused the
# attach, cannot put back a trigger it disabled; a superuser can.
# It needs the enterprise extension installed and is skipped where it is
# not.
# ============================================================================

my $conf = qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
};

my $root = File::Spec->rel2abs(dirname(__FILE__) . '/../../..');
# The audit log is created on first use; this creates it.
my $audit_sql = 'SELECT plexaridb.pdb_audit_log_create()';

my $node = PostgreSQL::Test::Cluster->new('audit_restore');
$node->init(extra => ['--data-checksums']);
$node->append_conf('postgresql.conf', $conf);
$node->start;

my $has_enterprise = $node->safe_psql('postgres',
    "SELECT count(*) FROM pg_available_extensions WHERE name = 'plexaridb_enterprise'");
if ($has_enterprise ne '1')
{
    $node->stop;
    plan skip_all => 'plexaridb_enterprise is not installed';
}

$node->safe_psql('postgres', 'CREATE ROLE tap_audit_owner LOGIN');

# What must survive: every row's id, shard and hashes; the heads; the
# seals; the leaf partitions; and the open emergency-access markers.
my %read = (
    rows => q{SELECT md5(string_agg(id || ':' || shard_id || ':' || prev_id || ':'
                                    || encode(prev_hash, 'hex') || ':' || encode(row_hash, 'hex'),
                                    ',' ORDER BY id))
                FROM plexaridb.pdb_audit_log},
    heads => q{SELECT string_agg(shard_id || ':' || genesis_id || ':' || last_id || ':'
                                 || encode(last_hash, 'hex'), ' ' ORDER BY shard_id)
                 FROM plexaridb.pdb_audit_chain_head},
    seals => q{SELECT string_agg(seal_id || ':' || sealed_max_id || ':' || encode(sealed_hash, 'hex'),
                                 ' ' ORDER BY seal_id)
                 FROM plexaridb.pdb_audit_seal},
    partitions => q{SELECT string_agg(c.relname, ' ' ORDER BY c.relname)
                      FROM pg_partition_tree('plexaridb.pdb_audit_log') t
                      JOIN pg_class c ON c.oid = t.relid WHERE t.isleaf},
    open_markers => q{SELECT count(*) FROM plexaridb.pdb_break_glass_report() WHERE still_open},
    shard_count => q{SELECT plexaridb.pdb_audit_shard_count()},
    resets => q{SELECT string_agg(reset_id || ':' || prev_genesis || ':' || new_genesis || ':' || reason,
                                  ' ' ORDER BY reset_id)
                  FROM plexaridb.pdb_audit_reset_log},
);
my $verify = q{SELECT ok || ':' || status FROM plexaridb.pdb_audit_verify()};
my $guard = q{SELECT coalesce(plexaridb._pdb_audit_chain_guard_problem(), 'none')};

# A database with both extensions, the audit module, a partition made at
# run time for an old month with a row in it, a shard count raised past the
# default, a chain reset, a seal between two batches of rows, and an
# emergency-access marker left open.  With $owner the audit
# log and its partitions belong to that role.
sub populate
{
    my ($db, $owner) = @_;
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->safe_psql($db, 'CREATE EXTENSION plexaridb');
    $node->safe_psql($db, "ALTER DATABASE $db SET search_path = plexaridb, public");
    $node->safe_psql($db, $audit_sql);
    $node->safe_psql($db, 'CREATE EXTENSION plexaridb_enterprise');
    $node->safe_psql($db, q{
        SELECT pdb_audit_log_ensure_partition('2025-01-15');
        INSERT INTO pdb_audit_log (operation, table_name, row_id, changed_at, source)
        VALUES ('INSERT', 'tap_old', '1', '2025-01-15', 'tap');
        SELECT pdb_audit_record('INSERT', 'tap_t', i::text, NULL, jsonb_build_object('n', i), 'tap')
          FROM generate_series(1, 20) i;
        INSERT INTO pdb_audit_chain_config (singleton, shard_count) VALUES (true, 10)
        ON CONFLICT (singleton) DO UPDATE SET shard_count = EXCLUDED.shard_count;
        SELECT pdb_audit_chain_reset('a restore drill') IS NOT NULL;
        SELECT pdb_audit_record('INSERT', 'tap_t', i::text, NULL, jsonb_build_object('n', i), 'tap')
          FROM generate_series(21, 30) i;
        SELECT pdb_audit_seal_export();
        SELECT pdb_audit_record('UPDATE', 'tap_t', i::text, '{}', jsonb_build_object('n', -i), 'tap')
          FROM generate_series(1, 10) i;
        SELECT pdb_break_glass_open('a restore drill');
    });
    if ($owner)
    {
        $node->safe_psql($db, qq{
            DO \$\$
            DECLARE r regclass;
            BEGIN
                FOR r IN SELECT relid FROM pg_partition_tree('pdb_audit_log') LOOP
                    EXECUTE format('ALTER TABLE %s OWNER TO $owner', r);
                END LOOP;
            END \$\$;
        });
    }
}

# Dump $src and restore it into a new $dst with ON_ERROR_STOP; returns the
# exit code and the messages.
sub dump_restore
{
    my ($src, $dst) = @_;
    my $dir = tempdir(CLEANUP => 1);
    $node->command_ok(['pg_dump', '-d', $node->connstr($src), '-f', "$dir/dump.sql"],
                      "pg_dump of $src");
    $node->safe_psql('postgres', "CREATE DATABASE $dst");
    my ($rc, $out, $err) = $node->psql($dst, undef, on_error_stop => 1,
                                       extra_params => ['-f', "$dir/dump.sql"]);
    # A dump without --create leaves out the database's settings.
    $node->safe_psql('postgres', "ALTER DATABASE $dst SET search_path = plexaridb, public");
    return ($rc, $err);
}

# ---------------------------------------------------------------------------
# Everything owned by the superuser.
# ---------------------------------------------------------------------------
populate('src');
is($node->safe_psql('src', $verify), 'true:ok', 'the source chain verifies');
my %before = map { $_ => $node->safe_psql('src', $read{$_}) } keys %read;
cmp_ok(scalar(split / /, $before{partitions}), '>=', 4,
       'the source has a default partition and partitions made at run time');
is($before{open_markers}, '1', 'and an open emergency-access marker');
is($before{shard_count}, '10', 'a raised shard count');
like($before{resets}, qr/a restore drill/, 'and a recorded chain reset');

my ($rc, $err) = dump_restore('src', 'dst');
is($rc, 0, 'the restore runs to the end with ON_ERROR_STOP');
unlike($err, qr/ERROR/, 'and reports no error');
like($err, qr/pdb_audit_log does not exist: the audit hash chain is not attached/,
     'CREATE EXTENSION found no audit log and warned');

for my $what (sort keys %read)
{
    is($node->safe_psql('dst', $read{$what}), $before{$what}, "the restore keeps the $what");
}
is($node->safe_psql('dst', $guard), 'none', 'the chain trigger is in force on every partition');
is($node->safe_psql('dst', $verify), 'true:ok', 'the restored chain verifies');

# The next row links to the tip its shard had in the source.
my %tip = map { my @f = split /:/; ($f[0] => $f[2]) } split / /, $before{heads};
my $new_id = $node->safe_psql('dst',
    q{SELECT pdb_audit_record('INSERT', 'tap_after', '1', NULL, '{}', 'tap')});
my ($shard, $prev) = split /\|/, $node->safe_psql('dst',
    "SELECT shard_id, prev_id FROM pdb_audit_log WHERE id = $new_id");
is($prev, $tip{$shard}, 'an insert after the restore links to the tip the source had');
is($node->safe_psql('dst', $verify), 'true:ok', 'and the chain still verifies');

# The seals taken before the dump (the reset's and the export's) all lie
# within the restored rows.
is($node->safe_psql('dst', q{
       SELECT count(*) FROM pdb_audit_seal s
        WHERE s.sealed_max_id <= (SELECT max(id) FROM pdb_audit_log)}),
   scalar(split / /, $before{seals}), 'the seals are there to check the restored rows against');

# The marker left open is reported, and an administrator closes it.
is($node->safe_psql('dst', q{
       SELECT string_agg(actor || ':' || reason, ' ') FROM pdb_break_glass_report() WHERE still_open}),
   'postgres:a restore drill', 'the open emergency-access marker is reported with its actor');
$node->safe_psql('dst', q{
    SELECT pdb_break_glass_close(open_id, 'closed after the restore')
      FROM pdb_break_glass_report() WHERE still_open});
is($node->safe_psql('dst', $read{open_markers}), '0', 'and an administrator closes it');

# Running the attach again changes nothing: the boundaries stay and the
# chain verifies.
my $heads_now = $node->safe_psql('dst', $read{heads});
$node->safe_psql('dst', 'SELECT pdb_audit_integrity_attach()');
is($node->safe_psql('dst', $read{heads}), $heads_now, 'a second attach moves no head');
is($node->safe_psql('dst', $verify), 'true:ok', 'and the chain verifies');

# ---------------------------------------------------------------------------
# The enterprise extension installed before the audit log exists: the
# install warns, rows written before the attach are counted when it runs,
# and the chain guards what comes after.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', 'CREATE DATABASE late');
$node->safe_psql('late', 'CREATE EXTENSION plexaridb');
$node->safe_psql('late', 'ALTER DATABASE late SET search_path = plexaridb, public');
my ($lrc, $lout, $lerr) = $node->psql('late', 'CREATE EXTENSION plexaridb_enterprise', on_error_stop => 1);
is($lrc, 0, 'the enterprise extension installs without the audit log');
like($lerr, qr/pdb_audit_log does not exist: the audit hash chain is not attached/, 'and warns');
# The owner of the log can truncate it, so a role that is neither a
# superuser nor the extension's owner does not create it, whatever it may
# create in the schema.
$node->safe_psql('late', q{
    CREATE ROLE tap_log_maker LOGIN;
    GRANT USAGE, CREATE ON SCHEMA plexaridb TO tap_log_maker});
($lrc, $lout, $lerr) = $node->psql('late', 'SELECT plexaridb.pdb_audit_log_create()',
                                   extra_params => ['-U', 'tap_log_maker']);
like($lerr, qr/only a superuser or the owner of the plexaridb extension may create it/,
     'a role that is not the owner does not create the audit log');
is($node->safe_psql('late', q{SELECT to_regclass('plexaridb.pdb_audit_log') IS NULL}), 't',
   'and none exists');
$node->safe_psql('late', $audit_sql);
$node->safe_psql('late', q{
    SELECT pdb_audit_record('INSERT', 'tap_early', i::text, NULL, '{}', 'tap') FROM generate_series(1, 3) i});
($lrc, $lout, $lerr) = $node->psql('late', $verify);
like($lerr, qr/column a\.shard_id does not exist/,
     'until the attach the verifier refuses: the log has no chain columns');
($lrc, $lout, $lerr) = $node->psql('late', 'SELECT pdb_audit_integrity_attach()', on_error_stop => 1);
like($lerr, qr/holds 3 row\(s\) written before the hash chain was attached/,
     'the first attach counts the rows written before it');
$node->safe_psql('late', q{SELECT pdb_audit_record('INSERT', 'tap_late', '1', NULL, '{}', 'tap')});
is($node->safe_psql('late', $verify), 'true:ok', 'and the chain verifies what comes after');
is($node->safe_psql('late', 'SELECT count(*) FROM pdb_audit_log WHERE row_hash IS NOT NULL'), '1',
   'which is hashed');

# ---------------------------------------------------------------------------
# The audit log owned by a role that is not a superuser.
# ---------------------------------------------------------------------------
populate('src_owned', 'tap_audit_owner');
%before = map { $_ => $node->safe_psql('src_owned', $read{$_}) } keys %read;
($rc, $err) = dump_restore('src_owned', 'dst_owned');
is($rc, 0, 'the restore of a log owned by another role runs to the end with ON_ERROR_STOP');
unlike($err, qr/ERROR/, 'and reports no error');
is($node->safe_psql('dst_owned', q{
       SELECT string_agg(DISTINCT pg_get_userbyid(c.relowner), ' ')
         FROM pg_partition_tree('plexaridb.pdb_audit_log') t JOIN pg_class c ON c.oid = t.relid}),
   'tap_audit_owner', 'the log and its partitions keep their owner');
for my $what ('rows', 'heads', 'seals')
{
    is($node->safe_psql('dst_owned', $read{$what}), $before{$what}, "the restore keeps the $what");
}
is($node->safe_psql('dst_owned', $guard), 'none', 'the chain trigger is in force');

# The owner may disable a trigger on its own table; the chain then reports
# unguarded, and only a superuser or the extension's owner puts it back.
$node->safe_psql('dst_owned', 'ALTER DATABASE dst_owned OWNER TO tap_audit_owner');
$node->safe_psql('dst_owned', 'GRANT USAGE ON SCHEMA plexaridb TO tap_audit_owner');
$node->safe_psql('dst_owned', 'ALTER TABLE pdb_audit_log DISABLE TRIGGER pdb_audit_chain_trg',
                 extra_params => ['-U', 'tap_audit_owner']);
is($node->safe_psql('dst_owned', $verify), 'false:unguarded', 'a disabled trigger leaves the chain unguarded');
my ($orc, $oout, $oerr) = $node->psql('dst_owned', 'SELECT pdb_audit_integrity_attach()',
                                      extra_params => ['-U', 'tap_audit_owner']);
like($oerr, qr/permission denied for function pdb_audit_integrity_attach/,
     'the table owner may not run the attach');
$node->safe_psql('dst_owned', 'GRANT EXECUTE ON FUNCTION pdb_audit_integrity_attach() TO tap_audit_owner');
($orc, $oout, $oerr) = $node->psql('dst_owned', 'SELECT pdb_audit_integrity_attach()',
                                   extra_params => ['-U', 'tap_audit_owner']);
like($oerr, qr/runs as a superuser or the owner of plexaridb_enterprise/,
     'granted it, the owner is still refused: the chain heads are not its to write');
isnt($node->safe_psql('dst_owned', $guard), 'none', 'and the trigger stays disabled');
$node->safe_psql('dst_owned', 'SELECT pdb_audit_integrity_attach()');
is($node->safe_psql('dst_owned', $guard), 'none', 'a superuser\'s attach puts the trigger back');
is($node->safe_psql('dst_owned', $verify), 'true:ok', 'and the chain verifies');

$node->stop;
done_testing();
