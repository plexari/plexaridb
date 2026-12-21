# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 083_journal_roll_replay.pl -- a journal position names the same entry on
# a primary and on whatever replays its WAL.
#
# A base file names the journal position it was built from as a segment
# number and an entry index.  The primary decides when the journal rolls to
# a new segment (past plexaridb.csr_journal_segment_mb, and at a TRUNCATE)
# and writes a WAL record of each roll; redo makes a segment when it
# replays such a record and at no other time.  So the journal a standby or
# a crash recovery fills has the primary's segments, each with the
# primary's entries:
#
#   1. a standby whose own segment size is far larger than the primary's
#      still has the primary's segments after size rolls;
#   2. after builds on both, which roll nothing;
#   3. after the primary stops without a shutdown and recovers, with the standby
#      following through it, and after the standby's own restart;
#   4. after a TRUNCATE, which rolls whatever the active segment holds;
#   5. a standby that lost segments rolls to the primary's next number
#      and warns of the gap;
#   6. and the roll records of a store since dropped make no segment in the
#      journal of the store made after it.
#
# A TRUNCATE's roll also empties the store of whatever replays it (4), and
# recovery finishes a TRUNCATE the primary stopped inside (7).
#
# Through the first four the standby's store answers as the primary's.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use File::Basename;

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1);
$primary->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$primary->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$primary->append_conf('postgresql.conf', "plexaridb.csr_journal_segment_mb = 1");
$primary->start;

$primary->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$primary->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapRoll', ARRAY['TapRoll'] FROM generate_series(983001, 983004) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (983001, 983002, 'TAP_ROLL');
});
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

my $db_oid = $primary->safe_psql('postgres',
    "SELECT oid FROM pg_database WHERE datname = 'postgres'");
my $store = "plexaridb_graph_store_${db_oid}_1";

my $answer_sql = q{
    SELECT (SELECT count(*) FROM pdb_edges_topology WHERE from_node BETWEEN 983000 AND 983999)
           || '|' ||
           (SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 983000 AND 983999)};

# The standby's segment size is the default, 64 times the primary's: were
# redo to roll by size, it would not roll once in this test.
$primary->backup('bkp');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'bkp', has_streaming => 1);
$standby->append_conf('postgresql.conf', "plexaridb.csr_journal_segment_mb = 64");
$standby->start;

# A server's journal: each segment's name and its entry count.  Every
# entry is 48 bytes after a header whose size the format fixes, so files
# of one name and one size hold as many entries.
sub journal
{
    my ($node) = @_;
    my $dir = $node->data_dir . '/pdb_csr';
    return [map { basename($_) . ':' . (-s $_) }
            sort grep { /\Q$store\E\.delta\.\d{8}$/ } glob("$dir/*")];
}

# The standby has replayed everything the primary wrote.  Redo's writes are
# in the files' sizes at once, flushed or not.
sub caught_up
{
    $primary->wait_for_catchup($standby, 'replay', $primary->lsn('insert'));
}

my $filler = 0;
sub fill_segment
{
    $filler++;
    $primary->safe_psql('postgres', qq{
        INSERT INTO pdb_edges (from_node, to_node, edge_type)
        SELECT 983003, 983004, 'TAP_ROLL_FILL_$filler' FROM generate_series(1, 40000);
    });
}

sub same_journal
{
    my ($what) = @_;
    caught_up();
    my $p = journal($primary);
    is_deeply(journal($standby), $p, "$what: the standby's segments are the primary's")
        or diag('primary: ' . join(' ', @$p));
    is($standby->safe_psql('postgres', $answer_sql),
       $primary->safe_psql('postgres', $answer_sql),
       "$what: the standby's store answers as the primary's");
    return scalar(@$p);
}

# ---------------------------------------------------------------------------
# 1. Size rolls.
# ---------------------------------------------------------------------------
my $n0 = scalar(@{journal($primary)});
fill_segment();
fill_segment();
my $n1 = same_journal('size rolls');
cmp_ok($n1, '>=', $n0 + 2, 'fixture: the primary rolled by size, twice at least');

# ---------------------------------------------------------------------------
# 2. Builds roll nothing, on either side.
# ---------------------------------------------------------------------------
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
fill_segment();
caught_up();
$standby->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (983002, 983004, 'TAP_ROLL');
});
caught_up();
my $s_newest3 = (sort map { /\.delta\.(\d{8}):/ ? $1 : () } @{journal($standby)})[-1];
my $p_newest3 = (sort map { /\.delta\.(\d{8}):/ ? $1 : () } @{journal($primary)})[-1];
is($s_newest3, $p_newest3, 'builds: the standby is in the primary\'s segment after a build of its own');
is_deeply([grep { /\.delta\.$p_newest3:/ } @{journal($standby)}],
          [grep { /\.delta\.$p_newest3:/ } @{journal($primary)}],
          'builds: and holds as many entries in it');
is($standby->safe_psql('postgres', $answer_sql), $primary->safe_psql('postgres', $answer_sql),
   'builds: the standby\'s store answers as the primary\'s');

# ---------------------------------------------------------------------------
# 3. The primary stops without a shutdown after more rolls, and recovers
#    from its WAL.
# ---------------------------------------------------------------------------
fill_segment();
fill_segment();
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (983004, 983001, 'TAP_ROLL');
});
my $before_stop = journal($primary);
$primary->stop('immediate');
$primary->start;
is_deeply(journal($primary), $before_stop,
          'crash: recovery leaves the primary the segments it had, each as long');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (983004, 983002, 'TAP_ROLL');
});
fill_segment();
caught_up();
my $p4 = (sort map { /\.delta\.(\d{8}):/ ? $1 : () } @{journal($primary)})[-1];
is_deeply([grep { /\.delta\.$p4:/ } @{journal($standby)}],
          [grep { /\.delta\.$p4:/ } @{journal($primary)}],
          'crash: the standby follows through it into the same segment, as long');
is($standby->safe_psql('postgres', $answer_sql), $primary->safe_psql('postgres', $answer_sql),
   'crash: the standby\'s store answers as the primary\'s');

# The standby's own restart replays from its last restartpoint over the
# segments it already made.
my $s_before = journal($standby);
$standby->stop('immediate');
$standby->start;
caught_up();
is_deeply(journal($standby), $s_before,
          'standby restart: replaying roll records again makes no segment twice');

# ---------------------------------------------------------------------------
# 4. A TRUNCATE rolls a segment that is not full, and one with nothing in
#    it; the writes after it land in the segment it opened.  The roll's
#    record says it is a TRUNCATE's, and redo empties the standby's store
#    as the TRUNCATE emptied the primary's.
# ---------------------------------------------------------------------------
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (983002, 983003, 'TAP_ROLL');
});
$primary->safe_psql('postgres', 'TRUNCATE pdb_nodes');
$primary->safe_psql('postgres', 'TRUNCATE pdb_nodes');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapRoll', ARRAY['TapRoll'] FROM generate_series(983001, 983004) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (983001, 983004, 'TAP_ROLL');
});
my $newest = (sort map { /\.delta\.(\d{8}):/ ? $1 : () } @{journal($primary)})[-1];
caught_up();
my $s_newest = (sort map { /\.delta\.(\d{8}):/ ? $1 : () } @{journal($standby)})[-1];
is($s_newest, $newest, 'truncate: the standby is in the segment the primary rolled to');
is_deeply([grep { /\.delta\.$newest:/ } @{journal($standby)}],
          [grep { /\.delta\.$newest:/ } @{journal($primary)}],
          'truncate: and holds as many entries in it');
is($standby->safe_psql('postgres', $answer_sql), $primary->safe_psql('postgres', $answer_sql),
   'truncate: the standby\'s store was emptied with the primary\'s and answers as it does');
is($standby->safe_psql('postgres', $answer_sql), '1|4',
   'truncate: one relationship and four nodes, the ones written after it');

# A base the standby builds now is from after the TRUNCATE.  Its restart
# replays the TRUNCATE's roll again, which must leave that base alone: a
# standby restarts from its last restartpoint, a restartpoint is made only
# at a checkpoint of the primary's, and the primary has made none since
# before the TRUNCATE.
$standby->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $s_trunc_log_at = -s $standby->logfile;
$standby->restart;
caught_up();
ok(-e $standby->data_dir . "/pdb_csr/$store.bin"
     && !$standby->log_contains('redo emptied the graph store', $s_trunc_log_at),
   'truncate: replayed again, the roll keeps a base built after it');
is($standby->safe_psql('postgres', $answer_sql), '1|4',
   'truncate: and the standby answers as before its restart');

# ---------------------------------------------------------------------------
# 5. A standby that lost its two newest segments, with the rolls that made
#    them behind its restartpoint, rolls to the primary's next number all
#    the same, and says what it lacks: the positions after the gap agree,
#    and a store that needs the missing segments is rebuilt.
# ---------------------------------------------------------------------------
fill_segment();
fill_segment();
$primary->safe_psql('postgres', 'CHECKPOINT');
caught_up();
$standby->safe_psql('postgres', 'CHECKPOINT');
$standby->stop;
{
    my @segs = sort grep { /\Q$store\E\.delta\.\d{8}$/ } glob($standby->data_dir . '/pdb_csr/*');
    die 'the standby has too few segments to lose two' unless @segs >= 3;
    unlink $segs[-1], $segs[-2] or die "unlink: $!";
}
fill_segment();
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (983001, 983003, 'TAP_ROLL');
});
my $s_log_at = -s $standby->logfile;
$standby->start;
caught_up();
my $p5 = (sort map { /\.delta\.(\d{8}):/ ? $1 : () } @{journal($primary)})[-1];
is_deeply([grep { /\.delta\.$p5:/ } @{journal($standby)}],
          [grep { /\.delta\.$p5:/ } @{journal($primary)}],
          'gap: the standby rolls to the primary\'s segment and holds as many entries in it');
ok($standby->log_contains('rolls to segment', $s_log_at),
   'gap: and warns of the segments it never made');
$standby->stop;

# ---------------------------------------------------------------------------
# 6. A store dropped and made again: the earlier store's roll records, which
#    a recovery passes on its way, make no segment in the new journal.
# ---------------------------------------------------------------------------
# The checkpoint puts the recovery's start after the earlier store's
# identity record and before its rolls, so nothing but the rolls' own
# position tells redo they belong to another store.
$primary->safe_psql('postgres', 'CHECKPOINT');
fill_segment();
fill_segment();
# A TRUNCATE's roll among them: replayed into the new store, it would empty it.
$primary->safe_psql('postgres', 'TRUNCATE pdb_nodes');
$primary->safe_psql('postgres', 'DROP EXTENSION plexaridb CASCADE');
$primary->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapRoll', ARRAY['TapRoll'] FROM generate_series(983001, 983004) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (983001, 983002, 'TAP_ROLL'), (983002, 983003, 'TAP_ROLL');
});
my $remade = journal($primary);
is(scalar(@$remade), 1, 'remade store: its journal is one segment');
my $remade_answer = $primary->safe_psql('postgres', $answer_sql);
$primary->stop('immediate');
my $p_log_at = -s $primary->logfile;
$primary->start;
# Not made and removed again by a later record either: redo warns of every
# segment it makes out of sequence, and the earlier store's numbers are far
# above this journal's.
ok(!$primary->log_contains('rolls to segment', $p_log_at),
   'remade store: redo makes no segment from the earlier store\'s roll records');
is_deeply(journal($primary), $remade,
          'remade store: recovery passes the earlier store\'s rolls and makes no segment');
is($primary->safe_psql('postgres', $answer_sql), $remade_answer,
   'remade store: and answers as before the crash');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (983003, 983004, 'TAP_ROLL');
    SELECT pdb_graph_store_build();
});
is($primary->safe_psql('postgres',
       "SELECT count(*) FROM pdb_edges_topology WHERE from_node BETWEEN 983000 AND 983999"),
   '3', 'remade store: a write after the recovery survives the next build');

# ---------------------------------------------------------------------------
# 7. A primary that stops without a shutdown inside a TRUNCATE, its journal
#    rolled and its base still there: recovery finds the roll's segment
#    already made and finishes the TRUNCATE from the roll's record.  The
#    TRUNCATE's transaction never committed, but a TRUNCATE does not empty
#    the store transactionally: one rolled back after its roll brings no
#    relationship back, and neither may one the server stopped inside.
#    Without the record the base would serve every relationship again.
# ---------------------------------------------------------------------------
{
    my $holder = $primary->background_psql('postgres');
    # The advisory key the 'truncate' pause point waits for.
    $holder->query_safe("SELECT pg_advisory_lock(x'5044425041555345'::bigint + 4)");
    my $tr = $primary->background_psql('postgres', on_error_stop => 0);
    my $trpid = $tr->query_safe('SELECT pg_backend_pid()');
    $tr->query_safe(q{SET plexaridb.debug_store_pause = 'truncate'});
    $tr->query_until(qr/truncating/, "\\echo truncating\nTRUNCATE pdb_nodes;\n");
    $primary->poll_query_until('postgres', qq{
        SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $trpid})
        or die 'the TRUNCATE never paused after its roll';
    ok(-e $primary->data_dir . "/pdb_csr/$store.bin",
       'interrupted truncate: the base is still there when the primary stops');
    $primary->stop('immediate');
    # The sessions died with the server.
    eval { $tr->quit };
    eval { $holder->quit };
    my $log_at = -s $primary->logfile;
    $primary->start;
    ok($primary->log_contains('redo emptied the graph store', $log_at),
       'interrupted truncate: recovery empties the store at the roll\'s record');
    # Before any session reads the store and publishes a new base.
    ok(!-e $primary->data_dir . "/pdb_csr/$store.bin",
       'interrupted truncate: the base from before it is gone');
    is($primary->safe_psql('postgres',
           "SELECT count(*) FROM pdb_edges_topology WHERE from_node BETWEEN 983000 AND 983999"),
       '0', 'interrupted truncate: and no truncated relationship comes back');
}

$primary->stop;
done_testing();
