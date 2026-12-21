# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 082_backup_hold.pl -- the store prunes nothing while a base backup runs.
#
# A file-level backup lists the data directory once and copies the files
# it listed later.  A journal segment the store prunes in between is
# missing from the copy, and the base file the copy holds can be the older
# one that needs it; the tool reports success and the restored store
# refuses to open.  So the store keeps its files from pg_backup_start() to
# pg_backup_stop() (or the session's end), and while a walsender serves
# pg_basebackup.
#
#   1. A backup taken the way pgBackRest and Barman take one, by hand: the
#      directory is listed and the base copied, then the server builds new
#      bases past a retention budget of zero, then the rest of the listed
#      files are copied.  The copy restores, and reads what the primary
#      reads.  A node written during the backup has its journal entry in a
#      listed file and its property bytes in a file made after the
#      listing, which the tool never copies: redo writes them.  The same
#      copy with the base as it was at the end of the backup, published
#      after the listing, restores too: that base names a journal position
#      in segments the copy does not hold, which redo makes where the
#      primary's roll records say, so a later build drops nothing.
#   2. The hold ends with pg_backup_stop(): the next build prunes.
#   3. A session that exits without stopping its backup gives the hold up.
#   4. A walsender serving pg_basebackup holds, and its end releases.
#   5. plexaridb.backup_hold_max_mb caps what a hold keeps, with a warning
#      that the backup must not be relied on.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use File::Basename;
use File::Copy;
use IPC::Run;

sub trim { my $s = shift; $s =~ s/^\s+|\s+$//g; return $s; }

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1);
$primary->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$primary->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
# No retained history at all, in segments of 1 MB: whatever a build may
# prune, it prunes.
$primary->append_conf('postgresql.conf', "plexaridb.csr_journal_keep_mb = 0");
$primary->append_conf('postgresql.conf', "plexaridb.csr_journal_segment_mb = 1");
$primary->start;

$primary->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$primary->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapHold', ARRAY['TapHold'] FROM generate_series(982001, 982004) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (982001, 982002, 'TAP_HOLD');
});
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

my $csr_dir = $primary->data_dir . '/pdb_csr';
my $db_oid = $primary->safe_psql('postgres',
    "SELECT oid FROM pg_database WHERE datname = 'postgres'");
my $store = "plexaridb_graph_store_${db_oid}_1";

# What the store answers: relationships by type, and the nodes.
my $answer_sql = q{
    SELECT (SELECT string_agg(edge_type_id || '=' || n, ',' ORDER BY edge_type_id)
              FROM (SELECT edge_type_id, count(*) AS n FROM pdb_edges_topology
                     WHERE from_node BETWEEN 982000 AND 982999 GROUP BY 1) t)
           || '|' ||
           (SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 982000 AND 982999)};

# The journal's segment files, oldest first.
sub segments
{
    my ($dir) = @_;
    my @s = sort grep { /\Q$store\E\.delta\.\d{8}$/ } glob("$dir/*");
    return @s;
}

# More than a segment's worth of journal in one commit, which rolls the
# journal: the segment it filled is then one a build may prune.  Returns
# that segment.
my $filler = 0;
sub fill_segment
{
    $filler++;
    $primary->safe_psql('postgres', qq{
        INSERT INTO pdb_edges (from_node, to_node, edge_type)
        SELECT 982003, 982004, 'TAP_HOLD_FILL_$filler' FROM generate_series(1, 40000);
    });
    my @full = grep { -s $_ > 1024 * 1024 } segments($csr_dir);
    die 'no journal segment past the segment size' unless @full;
    return $full[-1];
}

# A write and a build: the build prunes below its own position.
my $next_id = 982100;
sub build_past
{
    $primary->safe_psql('postgres', qq{
        INSERT INTO pdb_nodes (node_id, node_type, node_labels)
        VALUES ($next_id, 'TapHold', ARRAY['TapHold']);
    });
    $next_id++;
    $primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
}

# ---------------------------------------------------------------------------
# 1. A backup by hand, with builds between its listing and its copy.
# ---------------------------------------------------------------------------
my $needed = fill_segment();
my @before = segments($csr_dir);
isnt($needed, $before[-1], 'fixture: the segment the base needs is full and no longer the active one');

my $backup = $primary->background_psql('postgres');
$backup->query_safe("SELECT pg_backup_start('tap_hold', true)");

# The tool lists the directory, and copies the base first.
my $backup_dir = $primary->backup_dir . '/by_hand';
mkdir $primary->backup_dir;
mkdir $backup_dir or die "mkdir $backup_dir: $!";
my %listed = map { basename($_) => 1 } grep { basename($_) !~ /^pgsql_tmp/ } glob("$csr_dir/*");
my $early_base = PostgreSQL::Test::Utils::tempdir() . '/base';
copy("$csr_dir/$store.bin", $early_base) or die "copy base: $!";

# The server moves on: two more bases, each of which prunes.
my $log_at = -s $primary->logfile;
build_past();
fill_segment();
build_past();
ok(-e $needed, 'by hand: the segment the copied base needs is kept past the budget');
ok($primary->log_contains('CSR journal kept past plexaridb.csr_journal_keep_mb: a base backup is running',
                          $log_at),
   'by hand: the build logs that it keeps the journal for the backup');

# The tool copies the rest: every file it listed, at its content now, and
# none that appeared since.
system('cp', '-a', $primary->data_dir . '/.', $backup_dir) == 0 or die 'cp failed';
unlink "$backup_dir/postmaster.pid", "$backup_dir/postmaster.opts";
foreach my $f (glob("$backup_dir/pdb_csr/*"))
{
    unlink $f unless $listed{basename($f)};
}
# The base as the copy took it, published after the listing, is kept aside
# for the second restore; this one gets the base of the listing.
my $late_base = PostgreSQL::Test::Utils::tempdir() . '/late_base';
copy("$backup_dir/pdb_csr/$store.bin", $late_base) or die "keep late base: $!";
copy($early_base, "$backup_dir/pdb_csr/$store.bin") or die "place base: $!";
my @missing = grep { !-e "$backup_dir/pdb_csr/$_" } sort keys %listed;
is(scalar(@missing), 0, 'by hand: every listed store file was there to copy')
    or diag("missing: @missing");

my $label = $backup->query_safe("SELECT labelfile FROM pg_backup_stop(false)");
$backup->quit;
open(my $lf, '>', "$backup_dir/backup_label") or die "backup_label: $!";
print $lf $label, "\n";
close $lf;
system('cp', '-a', $primary->data_dir . '/pg_wal/.', "$backup_dir/pg_wal") == 0 or die 'cp wal failed';

# The second copy: the same files, with the late base.
my $late_dir = $primary->backup_dir . '/by_hand_late';
system('cp', '-a', $backup_dir, $late_dir) == 0 or die 'cp late failed';
copy($late_base, "$late_dir/pdb_csr/$store.bin") or die "place late base: $!";
my @copied = segments("$late_dir/pdb_csr");
my @live = segments($csr_dir);
cmp_ok(scalar(@copied), '<', scalar(@live),
       'fixture: the journal rolled after the listing, into segments the copy lacks');

my $want = $primary->safe_psql('postgres', $answer_sql);
my $restored = PostgreSQL::Test::Cluster->new('restored');
$restored->init_from_backup($primary, 'by_hand');
$restored->start;
is($restored->safe_psql('postgres', $answer_sql), $want,
   'by hand: the restored store answers as the primary does');
ok($restored->log_contains("1 journaled records' bytes written again"),
   'by hand: redo wrote the bytes of an entry the copied journal held without them');
# And goes on: a write and a build of its own, read back.
$restored->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (982002, 982003, 'TAP_HOLD_AFTER');
    SELECT pdb_graph_store_build();
});
is($restored->safe_psql('postgres',
       "SELECT count(*) FROM pdb_edges_topology WHERE from_node = 982002 AND to_node = 982003"),
   '1', 'by hand: the restored store takes a write and a build');
$restored->stop;

# The late base.  Redo refills the entries the copy lacks into segments of
# the primary's numbers, so the position the base names means here what it
# meant there: the answer is the primary's, and a build after a write
# keeps the write.  Were the entries refilled under other numbers, the
# build would take the write for one the base already holds.
my $late = PostgreSQL::Test::Cluster->new('restored_late');
$late->init_from_backup($primary, 'by_hand_late');
$late->start;
is($late->safe_psql('postgres', $answer_sql), $want,
   'late base: the restored store answers as the primary does');
is_deeply([map { basename($_) . ':' . (-s $_) } segments($late->data_dir . '/pdb_csr')],
          [map { basename($_) . ':' . (-s $_) } @live],
          'late base: redo made the segments the primary rolled to, each as long');
$late->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (982002, 982003, 'TAP_HOLD_AFTER');
    SELECT pdb_graph_store_build();
});
is($late->safe_psql('postgres',
       "SELECT count(*) FROM pdb_edges_topology WHERE from_node = 982002 AND to_node = 982003"),
   '1', 'late base: a relationship written after the restore survives the next build');
is($late->safe_psql('postgres',
       "SELECT count(*) FROM pdb_edges_topology WHERE from_node = 982003 AND to_node = 982004"),
   $primary->safe_psql('postgres',
       "SELECT count(*) FROM pdb_edges_topology WHERE from_node = 982003 AND to_node = 982004"),
   'late base: and so does everything replayed before it');
$late->stop;

# ---------------------------------------------------------------------------
# 2. Stopped, the hold is gone.
# ---------------------------------------------------------------------------
build_past();
ok(!-e $needed, 'after pg_backup_stop: the next build prunes the segment');

# ---------------------------------------------------------------------------
# 3. A session that ends without stopping its backup.
# ---------------------------------------------------------------------------
my $kept3 = fill_segment();
$backup = $primary->background_psql('postgres');
$backup->query_safe("SELECT pg_backup_start('tap_hold_exit', true)");
build_past();
build_past();
ok(-e $kept3, 'session exit: held while the session is in a backup');
my $backup_pid = trim($backup->query_safe('SELECT pg_backend_pid()'));
$backup->quit;
$primary->poll_query_until('postgres',
    "SELECT NOT EXISTS (SELECT 1 FROM pg_stat_activity WHERE pid = $backup_pid)")
    or die 'the backup session did not end';
build_past();
ok(!-e $kept3, 'session exit: the hold went with the session');

# ---------------------------------------------------------------------------
# 4. pg_basebackup.
# ---------------------------------------------------------------------------
my $kept4 = fill_segment();
my $bb_dir = PostgreSQL::Test::Utils::tempdir() . '/bb';
my ($bb_in, $bb_out, $bb_err) = ('', '', '');
# At the slowest rate it accepts, so that it is still copying while the
# server builds.
my $bb = IPC::Run::start(
    ['pg_basebackup', '-D', $bb_dir, '-d', $primary->connstr('postgres'),
     '--checkpoint=fast', '--max-rate=32k', '--wal-method=none', '--no-sync'],
    '<', \$bb_in, '>', \$bb_out, '2>', \$bb_err);
$primary->poll_query_until('postgres',
    "SELECT EXISTS (SELECT 1 FROM pg_stat_replication WHERE state = 'backup')")
    or die 'pg_basebackup did not start';
build_past();
build_past();
ok(-e $kept4, 'pg_basebackup: held while a walsender serves the backup');
$bb->kill_kill;
$primary->poll_query_until('postgres',
    "SELECT NOT EXISTS (SELECT 1 FROM pg_stat_replication WHERE state = 'backup')")
    or die 'the walsender did not end';
build_past();
ok(!-e $kept4, 'pg_basebackup: released when the walsender ends');

# ---------------------------------------------------------------------------
# 5. The cap.
# ---------------------------------------------------------------------------
my $kept5 = fill_segment();
$backup = $primary->background_psql('postgres');
$backup->query_safe("SELECT pg_backup_start('tap_hold_cap', true)");
build_past();
build_past();
ok(-e $kept5, 'cap: held without one');
$primary->append_conf('postgresql.conf', 'plexaridb.backup_hold_max_mb = 0');
$primary->reload;
$log_at = -s $primary->logfile;
build_past();
ok(!-e $kept5, 'cap: past plexaridb.backup_hold_max_mb the segment is pruned');
ok($primary->log_contains('Do not rely on that backup', $log_at),
   'cap: a warning says the backup must not be relied on');
$backup->query_safe("SELECT labelfile FROM pg_backup_stop(false)");
$backup->quit;

# The cap set the backup of that moment aside, not the next one.
$primary->append_conf('postgresql.conf', 'plexaridb.backup_hold_max_mb = -1');
$primary->reload;
my $kept6 = fill_segment();
$backup = $primary->background_psql('postgres');
$backup->query_safe("SELECT pg_backup_start('tap_hold_next', true)");
build_past();
build_past();
ok(-e $kept6, 'cap: a backup begun after the cap was passed is held for');
$backup->query_safe("SELECT labelfile FROM pg_backup_stop(false)");
$backup->quit;

$primary->stop;
done_testing();
