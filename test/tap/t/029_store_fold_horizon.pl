# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 029_store_fold_horizon.pl -- a store build folds only what every snapshot
# sees alike, wherever the snapshot comes from.
#
# A base's rows pass every snapshot.  A build may fold into it only a change
# whose writer committed before every snapshot that will read the base was
# taken; the rest stays in the delta and the journal, judged per snapshot.
# The isolation specs (store_rebuild_snapshot, store_fold_prepared) cover
# sessions of one server; this test covers the cases that need more than
# one connection's choreography or a second server:
#
#   1. an exported snapshot imported after another session's write and
#      build: the importer reads the exporter's graph;
#   2. a hot standby: a manual build there, while a standby transaction
#      holds a snapshot older than a replayed write, leaves that write out
#      of the base the transaction reads;
#   3. a build that reads the journal because the delta buffer overflowed,
#      while a prepared transaction's write sits in it: the write is kept
#      for when the transaction commits;
#   4. a parallel scan whose leader reads an older base than the newest:
#      its workers map the leader's version, which the build linked under
#      a pgsql_tmp_ name (a base backup leaves it out), and answer; the
#      link goes when the last transaction that holds it ends -- at
#      commit, abort, PREPARE TRANSACTION or the backend's exit -- and a
#      savepoint rolled back keeps it;
#   5. a minor fold (segmented store) takes the same admission, and a build
#      after a fold keeps what the fold moved into a segment;
#   6. a build inside a function is judged by the function's snapshot, not
#      by the calling statement's older one.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $count_sql = q{
    SELECT (SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 929000 AND 929099)
           || '|' ||
           (SELECT count(*) FROM pdb_edges_topology WHERE from_node BETWEEN 929000 AND 929099)};

sub trim { my $s = shift; $s =~ s/^\s+|\s+$//g; return $s; }

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1);
$primary->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$primary->append_conf('postgresql.conf', "plexaridb.csr_wal_enabled = on");
$primary->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$primary->append_conf('postgresql.conf', "plexaridb.segmented_store = on");
# The delta's capacity, which section 3's filler is sized to exceed.
$primary->append_conf('postgresql.conf', "plexaridb.delta_capacity = 100000");
$primary->append_conf('postgresql.conf', "max_prepared_transactions = 4");
$primary->start;

$primary->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$primary->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapFold', ARRAY['TapFold'] FROM generate_series(929001, 929003) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (929001, 929002, 'TAP_FOLD');
});
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($primary->safe_psql('postgres', $count_sql), '3|1', 'fixture: 3 nodes, 1 relationship');

# ---------------------------------------------------------------------------
# 1. An exported snapshot, imported after a write and a build.
# ---------------------------------------------------------------------------
my $exporter = $primary->background_psql('postgres');
$exporter->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
my $snap = trim($exporter->query_safe('SELECT pg_export_snapshot()'));

$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (929004, 'TapFold', ARRAY['TapFold']);
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (929002, 929003, 'TAP_FOLD');
});
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

my $importer = $primary->background_psql('postgres');
$importer->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$importer->query_safe("SET TRANSACTION SNAPSHOT '$snap'");
is(trim($importer->query_safe($count_sql)), '3|1',
   'exported snapshot: the importer reads the exporter\'s graph after a build');
$importer->query_safe('COMMIT');
$importer->quit;
is(trim($exporter->query_safe($count_sql)), '3|1',
   'exported snapshot: the exporter reads its own graph');
$exporter->query_safe('COMMIT');
$exporter->quit;
is($primary->safe_psql('postgres', $count_sql), '4|2',
   'exported snapshot: a new transaction sees the write');

# The held change reaches the base once nothing older reads.
# The build's figures are its backend's: one session builds and asks.
my @held = split /\n/, $primary->safe_psql('postgres', q{
    SELECT pdb_graph_store_build();
    SELECT (regexp_match(pdb_graph_store_info(), 'build_fold_held=(\d+)'))[1];
});
is($held[-1], '0', 'a build after the snapshot ends holds nothing back');

# ---------------------------------------------------------------------------
# 2. A hot standby: the same machinery, and the manual build stays allowed.
# ---------------------------------------------------------------------------
$primary->backup('bkp');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'bkp', has_streaming => 1);
$standby->start;
$primary->wait_for_catchup($standby, 'replay', $primary->lsn('insert'));
is($standby->safe_psql('postgres', $count_sql), '4|2', 'standby: replicated fixture');

my $s_reader = $standby->background_psql('postgres');
$s_reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$s_reader->query_safe('SELECT 1');

$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (929005, 'TapFold', ARRAY['TapFold']);
});
$primary->wait_for_catchup($standby, 'replay', $primary->lsn('insert'));
$standby->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

is(trim($s_reader->query_safe($count_sql)), '4|2',
   'standby: a transaction older than a replayed write does not read it after a standby build');
$s_reader->query_safe('COMMIT');
$s_reader->quit;
is($standby->safe_psql('postgres', $count_sql), '5|2',
   'standby: a new transaction reads the replayed write');

$standby->stop;

# ---------------------------------------------------------------------------
# 3. The journal branch: a build after the delta buffer overflowed keeps a
#    prepared transaction's write in the delta, and the write is there when
#    the transaction commits.
# ---------------------------------------------------------------------------
$primary->safe_psql('postgres', q{
    BEGIN;
    UPDATE pdb_nodes SET properties = jsonb_build_object('v', 10) WHERE node_id = 929001;
    PREPARE TRANSACTION 'tap_fold_journal';
});
# Two buffer entries per relationship: past the buffer's 100,000.  The
# filler sits between two nodes outside the counted range (and outside the
# parallel count's residue below).
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (939003, 'TapFoldFill', ARRAY['TapFoldFill']),
           (939004, 'TapFoldFill', ARRAY['TapFoldFill']);
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 939003, 939004, 'TAP_FOLD_FILL' FROM generate_series(1, 50300);
});
like($primary->safe_psql('postgres', 'SELECT pdb_graph_store_info()'),
     qr/dropped=[1-9]/, 'journal branch: the delta buffer overflowed');
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $v_sql = q{SELECT coalesce(properties ->> 'v', 'none') FROM pdb_nodes WHERE node_id = 929001};
is($primary->safe_psql('postgres', $v_sql), 'none',
   'journal branch: the prepared write is not in the base');
$primary->safe_psql('postgres', "COMMIT PREPARED 'tap_fold_journal'");
is($primary->safe_psql('postgres', $v_sql), '10',
   'journal branch: the prepared write is there when it commits');
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($primary->safe_psql('postgres', $v_sql), '10',
   'journal branch: and the next build takes it in');

# ---------------------------------------------------------------------------
# 4. A parallel scan: every participant reads the leader's base, the
#    newest or a version a build superseded.
# ---------------------------------------------------------------------------
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapFoldPar', ARRAY['TapFoldPar'] FROM generate_series(1, 300000) i;
});
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$primary->safe_psql('postgres', 'ANALYZE pdb_nodes');
my $par_sql = q{SELECT count(*) FROM pdb_nodes WHERE node_id % 7 = 1};
my $csr_dir = $primary->data_dir . '/pdb_csr';
my $info_sql = 'SELECT pdb_graph_store_info()';
# The superseded versions' links in a store directory.
sub version_links { my @l = glob(shift() . '/pgsql_tmp_pdb_*'); return scalar(@l); }
# A session set to run the count in parallel.
sub parallel_session
{
    my $s = $primary->background_psql('postgres', on_error_stop => 0);
    $s->query_safe('SET parallel_setup_cost = 0');
    $s->query_safe('SET parallel_tuple_cost = 0');
    $s->query_safe('SET max_parallel_workers_per_gather = 2');
    $s->query_safe('SET min_parallel_table_scan_size = 0');
    # The scan's price is mostly its pages, which workers do not divide.
    $s->query_safe('SET seq_page_cost = 0');
    return $s;
}
my $next_par_id = 300007;
# Another session's write and build: supersedes every open reader's base.
sub build_past
{
    $primary->safe_psql('postgres', qq{
        INSERT INTO pdb_nodes (node_id, node_type, node_labels)
        VALUES ($next_par_id, 'TapFoldPar', ARRAY['TapFoldPar']);
    });
    $next_par_id += 7;
    $primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
}
my $par = parallel_session();
like($par->query_safe("EXPLAIN (COSTS OFF) $par_sql"), qr/Parallel Seq Scan on pdb_nodes/,
     'parallel: the count runs as a parallel scan');
$par->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
is(trim($par->query_safe($par_sql)), '42858',
   'parallel: workers on the leader\'s base answer');
build_past();
like($par->query_safe("EXPLAIN (COSTS OFF) $par_sql"), qr/Parallel Seq Scan on pdb_nodes/,
     'parallel: after another session\'s build the count still plans as a parallel scan');
is(trim($par->query_safe($par_sql)), '42858',
   'parallel: after another session\'s build the workers read the leader\'s superseded base');
is($par->{stderr}, '', 'parallel: and nothing refused');
$par->query_safe('SET parallel_leader_participation = off');
is(trim($par->query_safe($par_sql)), '42858',
   'parallel: with the leader not participating, every row a worker\'s');
$par->query_safe('RESET parallel_leader_participation');
is(version_links($csr_dir), 1,
   'parallel: the superseded base is linked under a pgsql_tmp_ name while a transaction holds it');
like($primary->safe_psql('postgres', $info_sql), qr/pinned_versions=1,/,
     'parallel: the slot counts the version');
my $par_holder = trim($par->query_safe('SELECT pg_backend_pid()'));
like($primary->safe_psql('postgres', $info_sql), qr/pinned_pids=$par_holder\b/,
     'parallel: the slot names the transaction that holds it');

# A base backup taken meanwhile carries the store, not the link.
$primary->backup('bkp_pinned');
my $bk_csr = $primary->backup_dir . '/bkp_pinned/pdb_csr';
my @bk_bases = glob("$bk_csr/plexaridb_graph_store_*");
ok(scalar(@bk_bases) >= 1, 'base backup: the store directory and its base are copied');
is(version_links($bk_csr), 0, 'base backup: the superseded version\'s link is left out');

# Abort releases it: the link goes, the slot holds no version.
$par->query_safe('ROLLBACK');
is(version_links($csr_dir), 0, 'release at abort: the link is gone');
like($primary->safe_psql('postgres', $info_sql), qr/pinned_versions=0,/,
     'release at abort: the slot holds no version');
is(trim($par->query_safe($par_sql)), '42859',
   'parallel: a fresh statement reads the newest base');

# Commit, and a savepoint rolled back keeps the transaction's pin.
$par->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$par->query_safe('SAVEPOINT s');
is(trim($par->query_safe($par_sql)), '42859', 'savepoint: the first read pins the base');
$par->query_safe('ROLLBACK TO SAVEPOINT s');
build_past();
is(trim($par->query_safe($par_sql)), '42859',
   'savepoint: after its rollback and another build, the workers still read the pinned base');
is(version_links($csr_dir), 1, 'savepoint: the version is still linked');
$par->query_safe('COMMIT');
is(version_links($csr_dir), 0, 'release at commit: the link is gone');
like($primary->safe_psql('postgres', $info_sql), qr/pinned_versions=0,/,
     'release at commit: the slot holds no version');

# PREPARE TRANSACTION releases it: a prepared transaction reads nothing.
$par->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
is(trim($par->query_safe($par_sql)), '42860', 'prepare: the read pins the base');
build_past();
is(version_links($csr_dir), 1, 'prepare: the version is linked');
$par->query_safe(q{UPDATE pdb_nodes SET properties = '{"p": 1}' WHERE node_id = 7});
$par->query_safe(q{PREPARE TRANSACTION 'tap_par_pinned'});
is(version_links($csr_dir), 0, 'release at prepare: the link is gone');
# Autovacuum runs here: an ANALYZE of a graph table pins the base it
# samples, and would count here if it registered a version
# (055_store_pin_autovacuum.pl holds that it does not).
# On a failure the sessions then on the server go into the log, to name
# the holder.
my $at_prepare = $primary->safe_psql('postgres', $info_sql);
like($at_prepare, qr/pinned_versions=0,/,
     'release at prepare: the slot holds no version')
  or diag($primary->safe_psql('postgres',
     q{SELECT pid, backend_type, state, xact_start, left(query, 80)
         FROM pg_stat_activity WHERE pid <> pg_backend_pid()}));
$primary->safe_psql('postgres', q{COMMIT PREPARED 'tap_par_pinned'});

# ANALYZE pins the base it samples and registers no version: it never
# leads a parallel plan.  A later read in the same transaction still
# registers.
my $an = $primary->background_psql('postgres');
$an->query_safe('SET max_parallel_workers_per_gather = 2');
$an->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$an->query_safe('ANALYZE pdb_nodes');
like($primary->safe_psql('postgres', $info_sql), qr/pinned_versions=0,/,
     'analyze: a transaction\'s ANALYZE registers no version');
$an->query_safe('SELECT count(*) FROM pdb_nodes WHERE node_id = 7');
like($primary->safe_psql('postgres', $info_sql), qr/pinned_versions=1,/,
     'analyze: a read after it in the transaction registers its version');
$an->query_safe('ROLLBACK');
$an->quit;
like($primary->safe_psql('postgres', $info_sql), qr/pinned_versions=0,/,
     'analyze: the rollback releases it');

# A backend that exits holding a pin releases it.
$par->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
is(trim($par->query_safe($par_sql)), '42861', 'backend exit: the read pins the base');
my $par_pid = trim($par->query_safe('SELECT pg_backend_pid()'));
build_past();
is(version_links($csr_dir), 1, 'backend exit: the version is linked');
$primary->safe_psql('postgres', "SELECT pg_terminate_backend($par_pid, 10000)");
$par->quit;
is(version_links($csr_dir), 0, 'release at backend exit: the link is gone');
like($primary->safe_psql('postgres', $info_sql), qr/pinned_versions=0,/,
     'release at backend exit: the slot holds no version');

unlike($primary->safe_psql('postgres', $info_sql), qr/pin_overflows=[1-9]/,
       'no registration was refused for a full table');

# The journal a registered version needs outlives the retention budget
# until its reader ends.  A node committed after the pinned base was built
# is in that base's journal only; at a budget of 0 and 1 MB segments, the
# next write rolls the journal and the next build would prune the segment
# that holds it.
$primary->append_conf('postgresql.conf', 'plexaridb.csr_journal_keep_mb = 0');
$primary->append_conf('postgresql.conf', 'plexaridb.csr_journal_segment_mb = 1');
$primary->reload;
my $first_segment = "$csr_dir/plexaridb_graph_store_" .
    $primary->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = 'postgres'") .
    '_1.delta.00000001';
ok(-s $first_segment > 1024 * 1024, 'journal floor: the first segment is past the segment size');
$primary->safe_psql('postgres', qq{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES ($next_par_id, 'TapFoldPar', ARRAY['TapFoldPar']);
});
$next_par_id += 7;
$par = parallel_session();
$par->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
is(trim($par->query_safe($par_sql)), '42863', 'journal floor: the read pins a base and its journal');
my $par_pid2 = trim($par->query_safe('SELECT pg_backend_pid()'));
my $log_at = -s $primary->logfile;
build_past();
build_past();
ok(-e $first_segment, 'journal floor: the segment the pinned base needs is kept past the budget');
ok($primary->log_contains(
       "CSR journal kept past plexaridb.csr_journal_keep_mb from segment 1: a transaction \\(pid $par_pid2\\)",
       $log_at),
   'journal floor: the build logs the journal it keeps, naming the reader');
is(trim($par->query_safe($par_sql)), '42863',
   'journal floor: after two builds the workers read the pinned base and its journal');
$par->query_safe('COMMIT');
$par->quit;
build_past();
ok(!-e $first_segment, 'journal floor: released with its reader, the next build prunes the segment');

# The claim is capped: past plexaridb.csr_pin_journal_max_mb the oldest
# pinned version's claim is dropped, its journal is pruned, and its reader's
# workers find no link and refuse (40001).  The segment the pin needs is
# written past 1 MB after the pin, so a commit rolls it, and the build
# that supersedes the version would prune it but for the claim; at a cap
# of 0 the claim goes.
sub journal_segment_files
{
    my @l = glob("$csr_dir/plexaridb_graph_store_*_1.delta.[0-9]*");
    return @l;
}
my $cap_count = trim($primary->safe_psql('postgres', $par_sql));
$par = parallel_session();
# READ COMMITTED: idle between statements it holds no snapshot, so the
# build folds the writes below and prunes the segment the pin claims.
$par->query_safe('BEGIN ISOLATION LEVEL READ COMMITTED');
is(trim($par->query_safe($par_sql)), $cap_count, 'journal cap: the read pins a base');
my $par_pid3 = trim($par->query_safe('SELECT pg_backend_pid()'));
my @cap_before = journal_segment_files();
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 939003, 939004, 'TAP_FOLD_FILL' FROM generate_series(1, 40000);
});
$log_at = -s $primary->logfile;
$primary->safe_psql('postgres', q{
    SET plexaridb.csr_pin_journal_max_mb = 0;
    SELECT pdb_graph_store_build();
});
ok($primary->log_contains(
       "CSR journal: dropped the claim of a store version a transaction \\(pid $par_pid3\\)", $log_at),
   'journal cap: the build drops the claim past the cap, naming the reader');
my %cap_now = map { $_ => 1 } journal_segment_files();
ok(scalar(grep { !$cap_now{$_} } @cap_before) >= 1,
   'journal cap: the segment the claim held is pruned');
is(version_links($csr_dir), 0, 'journal cap: the dropped version has no link');
# The reader's own journal went with the claim: its next read refuses --
# a worker with 40001 (no link), the leader with 72000 (snapshot too old),
# whichever reaches the store first -- and never answers from another base.
$par->query_safe('SET parallel_leader_participation = off');
$par->query($par_sql);
like($par->{stderr}, qr/could not serialize access: a parallel worker mapped a different graph store base|graph store snapshot too old/,
     'journal cap: its reader\'s parallel read refuses');
$par->{stderr} = '';
$par->query_safe('ROLLBACK');
$par->quit;
like($primary->safe_psql('postgres', $info_sql), qr/pinned_versions=0,/,
     'journal cap: released at the end, the slot holds no version');

# The drop from a commit's roll, not only a build's prune: the claim is
# kept past the budget by one build, then a commit that rolls the journal
# under a cap of 0 drops it.
$par = parallel_session();
$par->query_safe('BEGIN ISOLATION LEVEL READ COMMITTED');
$par->query_safe($par_sql);
my $par_pid4 = trim($par->query_safe('SELECT pg_backend_pid()'));
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 939003, 939004, 'TAP_FOLD_FILL' FROM generate_series(1, 40000);
});
build_past();
$log_at = -s $primary->logfile;
$primary->safe_psql('postgres', q{
    SET plexaridb.csr_pin_journal_max_mb = 0;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 939003, 939004, 'TAP_FOLD_FILL' FROM generate_series(1, 40000);
});
ok($primary->log_contains(
       "CSR journal: dropped the claim of a store version a transaction \\(pid $par_pid4\\)", $log_at),
   'journal cap: a commit that rolls the journal drops the claim too');
is(version_links($csr_dir), 0, 'journal cap: the version dropped by the roll has no link');
$par->query_safe('ROLLBACK');
$par->quit;

# A full table gives up an entry whose claim was dropped: eight readers
# pin eight versions, every claim is dropped past the cap, and a ninth
# registers in a dropped entry's place -- no overflow, and its workers read
# its version after another build.
my @stuck;
for my $k (1 .. 8)
{
    my $h = parallel_session();
    $h->query_safe('BEGIN ISOLATION LEVEL READ COMMITTED');
    $h->query_safe($par_sql);
    push @stuck, $h;
    build_past();
}
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 939003, 939004, 'TAP_FOLD_FILL' FROM generate_series(1, 40000);
});
$log_at = -s $primary->logfile;
$primary->safe_psql('postgres', q{
    SET plexaridb.csr_pin_journal_max_mb = 0;
    SELECT pdb_graph_store_build();
});
ok($primary->log_contains("CSR journal: dropped the claim", $log_at),
   'dropped entries: the eight claims are dropped past the cap');
my $reuse_overflows = ($primary->safe_psql('postgres', $info_sql) =~ /\bpin_overflows=(\d+)/)[0];
my $ninth_reader = parallel_session();
$ninth_reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
my $ninth_pinned = trim($ninth_reader->query_safe($par_sql));
like($primary->safe_psql('postgres', $info_sql), qr/\bpin_overflows=$reuse_overflows\b/,
     'dropped entries: the ninth transaction registers without an overflow');
build_past();
is(version_links($csr_dir), 1, 'dropped entries: the ninth transaction\'s version is linked');
is(trim($ninth_reader->query_safe($par_sql)), $ninth_pinned,
   'dropped entries: its workers read its version after another build');
$ninth_reader->query_safe('COMMIT');
$ninth_reader->quit;
for my $h (@stuck)
{
    $h->query_safe('ROLLBACK');
    $h->quit;
}
like($primary->safe_psql('postgres', $info_sql), qr/pinned_versions=0,/,
     'dropped entries: all released, the old readers\' releases leave the table as it is');

$primary->append_conf('postgresql.conf', 'plexaridb.csr_journal_segment_mb = 64');
$primary->append_conf('postgresql.conf', 'plexaridb.csr_journal_keep_mb = 1024');
$primary->reload;

# The table holds 8 versions a database.  Eight transactions each pin a
# version that a build then supersedes; a ninth is refused once, however
# many rows it reads (one overflow counted), and its parallel read after
# another build refuses (40001); the eight still answer.
sub info_field
{
    my ($field) = @_;
    my $info = $primary->safe_psql('postgres', $info_sql);
    return $info =~ /\b$field=(\d+)/ ? $1 : -1;
}
my @holders;
my @holder_counts;
for my $k (1 .. 8)
{
    my $h = parallel_session();
    $h->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
    push @holder_counts, trim($h->query_safe($par_sql));
    push @holders, $h;
    build_past();
}
is(info_field('pinned_versions'), 8, 'full table: eight superseded versions registered');
my $overflows = info_field('pin_overflows');
my $ninth = parallel_session();
$ninth->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$ninth->query_safe('SELECT count(*) FROM pdb_nodes');
my $ninth_count = trim($ninth->query_safe($par_sql));
$ninth->query_safe('SELECT count(*) FROM pdb_nodes WHERE node_id > 0');
is(info_field('pin_overflows'), $overflows + 1,
   'full table: the ninth transaction is refused once, whatever it reads');
build_past();
$ninth->query($par_sql);
like($ninth->{stderr}, qr/could not serialize access: a parallel worker mapped a different graph store base/,
     'full table: the ninth transaction\'s parallel read after a build refuses (40001)');
$ninth->{stderr} = '';
$ninth->query_safe('ROLLBACK');
$ninth->quit;
for my $k (0 .. 7)
{
    is(trim($holders[$k]->query_safe($par_sql)), $holder_counts[$k],
       "full table: registered transaction " . ($k + 1) . " still answers on its version");
    $holders[$k]->query_safe('COMMIT');
    $holders[$k]->quit;
}
is(info_field('pinned_versions'), 0, 'full table: all released');
is(version_links($csr_dir), 0, 'full table: no link left');

# A minor fold after the pin writes a fold segment the pinned base did not
# have.  A worker maps only its leader's segments and keys its view by its
# leader's mapping time, so both read the folded edge once, from the
# journal: a worker that also mapped the new segment would count it twice.
my $seg_sql = q{SELECT count(*) FROM pdb_edges_topology WHERE from_node + 0 = 939003};
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (939003, 939004, 'TAP_FOLD_SEG');
});
my $seg = parallel_session();
$seg->query_safe('SET enable_indexscan = off');
$seg->query_safe('SET enable_bitmapscan = off');
like($seg->query_safe("EXPLAIN (COSTS OFF) $seg_sql"), qr/Parallel/,
     'segments: the edge count runs in parallel');
my $seg_expect = trim($primary->safe_psql('postgres', $seg_sql));
$seg->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
is(trim($seg->query_safe($seg_sql)), $seg_expect, 'segments: the read pins a base with no segment');
ok($primary->safe_psql('postgres', 'SELECT pdb_graph_store_minor_fold()') > 0,
   'segments: a minor fold after the pin writes a segment');
$seg->query_safe('SET parallel_leader_participation = off');
is(trim($seg->query_safe($seg_sql)), $seg_expect,
   'segments: workers read the leader\'s segments, the folded edge once');
build_past();
is(trim($seg->query_safe($seg_sql)), $seg_expect,
   'segments: and on the superseded version\'s link');
$seg->query_safe('COMMIT');
$seg->quit;

# ---------------------------------------------------------------------------
# 5. The minor fold: the same admission, and a build keeps its segment's
#    changes.
# ---------------------------------------------------------------------------
# A build first: the delta holds nothing older than the reader below.
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $reader = $primary->background_psql('postgres');
$reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$reader->query_safe('SELECT 1');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (929003, 929004, 'TAP_FOLD');
});
is($primary->safe_psql('postgres', 'SELECT pdb_graph_store_minor_fold()'), '0',
   'minor fold: a change an open snapshot cannot see is not folded');
is(trim($reader->query_safe($count_sql)), '5|2',
   'minor fold: the open snapshot reads its graph');
$reader->query_safe('COMMIT');
$reader->quit;
ok($primary->safe_psql('postgres', 'SELECT pdb_graph_store_minor_fold()') > 0,
   'minor fold: folds the change once no snapshot older than it remains');
is($primary->safe_psql('postgres', $count_sql), '5|3',
   'minor fold: the segment serves the change');
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($primary->safe_psql('postgres', $count_sql), '5|3',
   'a build after a minor fold keeps the change the fold moved into a segment');

# ---------------------------------------------------------------------------
# 6. A build inside a function: the building backend is judged by its
#    active snapshot, not by the older snapshot of the statement that
#    called the function.  That snapshot's xmin is held down by a
#    transaction running in ANOTHER database; judged by the backend's xmin,
#    the build would hold back writes committed before the statement
#    began.
# ---------------------------------------------------------------------------
$primary->safe_psql('postgres', 'CREATE DATABASE fold_other');
$primary->safe_psql('postgres', q{
    CREATE FUNCTION tap_fold_build_after_lock() RETURNS text LANGUAGE plpgsql AS $$
    BEGIN
        PERFORM pg_advisory_lock(929600);
        PERFORM pg_advisory_unlock(929600);
        PERFORM pdb_graph_store_build();
        RETURN (regexp_match(pdb_graph_store_info(), 'build_fold_held=(\d+)'))[1];
    END $$;
});
# A writer running in another database, its xid older than the write
# below: it holds every new snapshot's xmin under that write.
my $other = $primary->background_psql('fold_other');
$other->query_safe('BEGIN');
$other->query_safe('SELECT txid_current()');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    VALUES (929006, 'TapFold', ARRAY['TapFold']);
});
# The lock the function waits on, held by a session with no transaction.
my $gate = $primary->background_psql('postgres');
$gate->query_safe('SELECT pg_advisory_lock(929600)');
# The calling statement takes its snapshot now, with the other writer
# running, then waits in the function.
my $caller = $primary->background_psql('postgres');
$caller->query_until(qr/started/, q{
    \echo started
    SELECT tap_fold_build_after_lock() AS held;
});
$primary->poll_query_until('postgres', q{
    SELECT count(*) > 0 FROM pg_stat_activity WHERE wait_event_type = 'Lock'
       AND query LIKE '%tap_fold_build_after_lock%'});
# The other writer ends; then the function goes on and builds under a new
# snapshot, while the calling statement's still holds the old xmin.
$other->query_safe('COMMIT');
$gate->query_safe('SELECT pg_advisory_unlock(929600)');
$caller->{run}->pump() until $caller->{stdout} =~ /^(\d+)\s*$/m || $caller->{timeout}->is_expired;
my ($held) = $caller->{stdout} =~ /^(\d+)\s*$/m;
is($held, '0', 'a build inside a function takes in what its own statement sees');
$caller->quit;
$gate->quit;
$other->quit;

$primary->stop;
done_testing();
