# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use Digest::SHA;
use File::Basename;
use File::Spec;
use File::Temp qw(tempdir);
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# The installer's two safeguards for an update: it installs a tarball only
# when the release's checksum file vouches for it, and --update brings the
# extension in every database to the version of the installed files.
#
# The checksum cases run the installer with --check, which verifies and
# changes nothing, so they need no write access to PostgreSQL's
# directories.  The --update cases run it against a cluster of this test.
# This tree has one version of the extension, so the update that succeeds
# is not exercised here: a database whose catalog is made to record an
# older version shows that the installer tries the update, reports the
# database it could not update, goes on to the others and exits non-zero.
# ============================================================================

my $installer = File::Spec->rel2abs(
    File::Spec->catfile(dirname(__FILE__), '..', '..', '..', 'install-remote.sh'));
my $dir = tempdir(CLEANUP => 1);

# ---------------------------------------------------------------------------
# The checksum file decides whether a tarball is installed.
# ---------------------------------------------------------------------------
my $pkg = "$dir/plexaridb-9.9.9-pg16-linux-amd64.tar.gz";
open(my $fh, '>', $pkg) or die $!;
print $fh "not a real tarball; only its bytes matter here\n";
close($fh);
my $sum = Digest::SHA->new(256)->addfile($pkg)->hexdigest;

sub sums_file
{
    my ($name, $content) = @_;
    open(my $s, '>', "$dir/$name") or die $!;
    print $s $content;
    close($s);
    return "$dir/$name";
}

my $good = sums_file('SHA256SUMS-good',
    ('0' x 64) . "  plexaridb-9.9.9-pg15-linux-amd64.tar.gz\n$sum  " . basename($pkg) . "\n");
my $wrong = sums_file('SHA256SUMS-wrong', ('a' x 64) . '  ' . basename($pkg) . "\n");
my $absent = sums_file('SHA256SUMS-absent', "$sum  plexaridb-9.9.9-pg15-linux-amd64.tar.gz\n");

my ($out, $err) = run_command(['bash', $installer, '--check', '--package', $pkg, '--checksums', $good]);
like($out, qr/Verified \Q@{[basename($pkg)]}\E \(SHA-256 $sum\)/, 'a tarball the checksum file vouches for is verified');

my $res = IPC::Run::run(['bash', $installer, '--check', '--package', $pkg, '--checksums', $wrong],
                        '>', \$out, '2>', \$err);
ok(!$res, 'a tarball with another checksum is refused');
like($out, qr/checksum mismatch for \Q@{[basename($pkg)]}\E; not installing it/, 'and the installer says why');

$res = IPC::Run::run(['bash', $installer, '--check', '--package', $pkg, '--checksums', $absent],
                     '>', \$out, '2>', \$err);
ok(!$res, 'a tarball the checksum file does not name is refused');
like($out, qr/has no checksum for \Q@{[basename($pkg)]}\E/, 'and the installer says why');

# Without --check the refusal comes before anything is unpacked or copied.
$res = IPC::Run::run(['bash', $installer, '--package', $pkg, '--checksums', $wrong],
                     '>', \$out, '2>', \$err);
ok(!$res, 'an install of a tarball with another checksum stops');
unlike($out, qr/Installing core extension/, 'before it installs a file');

# ---------------------------------------------------------------------------
# --update: every database that has the extension, and only those.
# ---------------------------------------------------------------------------
my $node = PostgreSQL::Test::Cluster->new('installer_update');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
});
$node->start;
$node->safe_psql('postgres', 'CREATE DATABASE upd_a');
$node->safe_psql('postgres', 'CREATE DATABASE upd_b');
$node->safe_psql('postgres', 'CREATE DATABASE upd_none');
$node->safe_psql($_, 'CREATE EXTENSION plexaridb') for qw(upd_a upd_b);
my $version = $node->safe_psql('upd_a', q{SELECT extversion FROM pg_extension WHERE extname = 'plexaridb'});

local $ENV{PGHOST} = $node->host;
local $ENV{PGPORT} = $node->port;
local $ENV{PGDATABASE} = 'postgres';

($out, $err) = run_command(['bash', $installer, '--update']);
like($out, qr/upd_a: already at \Q$version\E/, '--update reports a database that is current');
like($out, qr/upd_b: already at \Q$version\E/, 'and the other');
unlike($out, qr/upd_none/, 'and leaves a database without the extension alone');
like($out, qr/Every database with PlexariDB is at \Q$version\E/, 'and says all are current');

# A catalog that records an older version, from which this tree has no
# upgrade script: the update is tried, fails there, and the run fails.
$node->safe_psql('upd_a', q{UPDATE pg_extension SET extversion = '0.0.1' WHERE extname = 'plexaridb'});
$res = IPC::Run::run(['bash', $installer, '--update'], '>', \$out, '2>', \$err);
ok(!$res, '--update fails when a database cannot be updated');
like($out, qr/upd_a: ALTER EXTENSION plexaridb UPDATE failed; the database is still at 0\.0\.1/,
     'naming the database and the version it is left at');
like($out, qr/upd_b: already at \Q$version\E/, 'after going on to the other databases');
like($out, qr/1 database\(s\) were not updated/, 'and counting the failures');
is($node->safe_psql('upd_a', q{SELECT match FROM plexaridb.pdb_check_version()}), 'f',
   'pdb_check_version() agrees that the database is behind');
$node->safe_psql('upd_a', qq{UPDATE pg_extension SET extversion = '$version' WHERE extname = 'plexaridb'});

# No server: nothing to update, and the installer says so.
$node->stop;
$res = IPC::Run::run(['bash', $installer, '--update'], '>', \$out, '2>', \$err);
ok(!$res, '--update fails without a running server');
like($out, qr/no running PostgreSQL server/, 'and says so');

done_testing();
