# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 018_store_recovery.pl — the graph store's recovery in tandem with
# PostgreSQL's.
#
# The store's base file names the journal position it was built from; the
# journal is appended at PRE_COMMIT and never truncated by a build.  A
# base backup copies both as ordinary files under $PGDATA/pdb_csr, so:
#
#   1. a restored base backup carries the topology WITHOUT a rebuild:
#      the base plus the journal replayed under the recovered commit log;
#      entries of transactions the recovery never saw commit are dropped,
#      and entries from beyond the recovered timeline are cut from the file;
#   2. a point-in-time recovery to a named restore point shows exactly the
#      edges committed before it, the store included;
#   3. a streaming standby receives the entries through the custom resource
#      manager's redo, appended to its own journal, and reads the topology
#      the primary wrote after the backup -- again without a rebuild.
#
# "Without a rebuild" is asserted on the base file itself: its checksum on
# every recovered node equals the primary's at backup time, and a rebuild
# writes a new file (a new journal position and transaction horizon in its
# header).  The janitor is off so nothing rebuilds behind the test's back.

use strict;
use warnings;
use Digest::MD5;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;

# Checksum of a node's base store file for the postgres database, graph 1.
sub store_md5
{
    my ($node) = @_;
    my $dboid = $node->safe_psql('postgres',
        "SELECT oid FROM pg_database WHERE datname = 'postgres'");
    my $path = $node->data_dir . "/pdb_csr/plexaridb_graph_store_${dboid}_1.bin";
    open(my $fh, '<:raw', $path) or return "missing: $path";
    my $md5 = Digest::MD5->new;
    $md5->addfile($fh);
    close($fh);
    return $md5->hexdigest;
}

# The entries of a node's active journal segment (graph 1): a header (16
# bytes when the format version after the magic is 3, 24 when 4, 48 when
# 5, whose last 24 bytes are the store identity and its record's LSN), then
# 48-byte entries (xid, op, in_default, edge_type, from_node, to_node,
# edge_id, lsn, crc, graph_id).
sub journal_entries
{
    my ($node, $dboid) = @_;
    my @segs = sort glob($node->data_dir
        . "/pdb_csr/plexaridb_graph_store_${dboid}_1.delta.[0-9]*");
    return () unless @segs;
    open(my $fh, '<:raw', $segs[-1]) or die "$segs[-1]: $!";
    local $/;
    my $buf = <$fh>;
    close($fh);
    my @e;
    my (undef, $version) = unpack('L L', $buf);
    for (my $off = ($version == 3 ? 16 : $version == 4 ? 24 : 48); $off + 48 <= length($buf); $off += 48)
    {
        my ($xid, $op, $indef, $etype, $from, $to, $id, $lsn, $crc, $gid) =
            unpack('L c c s q q q Q L L', substr($buf, $off, 48));
        push @e, { op => $op, to => $to, id => $id, seq => $gid, lsn => $lsn };
    }
    return @e;
}

# Zero a record's header and bytes in a blob log: what a record whose
# writeback never happened reads back as after an OS crash.
sub zero_blob_record
{
    my ($node, $dboid, $seq, $off) = @_;
    my $path = sprintf("%s/pdb_csr/plexaridb_graph_store_%s_1.blob.%08d",
                       $node->data_dir, $dboid, $seq);
    open(my $fh, '+<:raw', $path) or die "$path: $!";
    seek($fh, $off, 0);
    my $h;
    read($fh, $h, 8) == 8 or die "$path: no record at $off";
    my ($len) = unpack('L', $h);
    seek($fh, $off, 0);
    print $fh ("\0" x (8 + $len));
    close($fh);
    return $len;
}

# The redo side file: whether redo has written since its last flush.
sub redo_mark_dirty
{
    my ($node, $dboid) = @_;
    my $path = $node->data_dir . "/pdb_csr/plexaridb_graph_store_${dboid}_1.delta.flushed";
    open(my $fh, '<:raw', $path) or return undef;
    my $buf;
    read($fh, $buf, 64);
    close($fh);
    my ($magic, $dirty) = unpack('L L', $buf);
    return $dirty;
}

my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1, has_archiving => 1);
$primary->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$primary->append_conf('postgresql.conf', "plexaridb.csr_wal_enabled = on");
$primary->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$primary->start;

$primary->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$primary->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# A five-node ring in the base, then two edges that live only in the journal.
$primary->safe_psql('postgres', q{
    SELECT pdb_create_node(1, 'person', '{"name": "Alice"}'::jsonb);
    SELECT pdb_create_node(2, 'person', '{"name": "Bob"}'::jsonb);
    SELECT pdb_create_node(3, 'person', '{"name": "Charlie"}'::jsonb);
    SELECT pdb_create_node(4, 'person', '{"name": "Diana"}'::jsonb);
    SELECT pdb_create_node(5, 'person', '{"name": "Eve"}'::jsonb);
    SELECT pdb_create_node(6, 'person', '{"name": "Frank"}'::jsonb);
    SELECT pdb_create_node(7, 'person', '{"name": "Grace"}'::jsonb);
    SELECT pdb_create_node(8, 'person', '{"name": "Heidi"}'::jsonb);
    SELECT pdb_create_edge(1, 2, 'knows');
    SELECT pdb_create_edge(2, 3, 'knows');
    SELECT pdb_create_edge(3, 4, 'knows');
    SELECT pdb_create_edge(4, 5, 'knows');
    SELECT pdb_create_edge(5, 1, 'knows');
});
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $base_md5 = store_md5($primary);
ok($base_md5 !~ /^missing/, 'primary: store built in store mode');

# Journal-only edge (after the base): Eve -> Frank.
$primary->safe_psql('postgres', q{ SELECT pdb_create_edge(5, 6, 'knows'); });

my $bfs_sql = q{
    SELECT array_agg(n ORDER BY n) FROM unnest(pdb_bfs_traversal(1, 6)) AS n
};
my $primary_bfs_at_backup = $primary->safe_psql('postgres', $bfs_sql);
is($primary_bfs_at_backup, '{1,2,3,4,5,6}',
   'primary: BFS reaches the journal-only edge through the store');

$primary->backup('bkp');

# After the backup: Frank -> Grace (before the restore point), then
# Grace -> Heidi (after it).
$primary->safe_psql('postgres', q{ SELECT pdb_create_edge(6, 7, 'knows'); });
$primary->safe_psql('postgres', q{ SELECT pg_create_restore_point('mid') });
$primary->safe_psql('postgres', q{ SELECT pdb_create_edge(7, 8, 'knows'); });
my $primary_bfs_final = $primary->safe_psql('postgres', $bfs_sql);
is($primary_bfs_final, '{1,2,3,4,5,6,7,8}', 'primary: all eight nodes reachable');

# Archive everything so a point-in-time recovery can reach the restore point.
my $switched = $primary->safe_psql('postgres', 'SELECT pg_walfile_name(pg_switch_wal())');
$primary->poll_query_until('postgres',
    "SELECT last_archived_wal = '$switched' FROM pg_stat_archiver")
  or die "WAL segment $switched was not archived";

# ---------------------------------------------------------------------------
# 1. Restore the base backup as is: the topology as of the backup, no rebuild.
# ---------------------------------------------------------------------------
my $restored = PostgreSQL::Test::Cluster->new('restored');
$restored->init_from_backup($primary, 'bkp');
$restored->start;

is($restored->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges'), '6',
   'restored: six edges as of the backup (heap)');
# The store is loaded on first use; touch it through a read.
my $r_bfs = $restored->safe_psql('postgres', $bfs_sql);
my $r_health = $restored->safe_psql('postgres',
    'SELECT loaded, stale FROM pdb_graph_store_health()');
is($r_bfs, '{1,2,3,4,5,6}',
   'restored: the journal-only edge is reachable through the store');
is($r_health, 't|f', 'restored: the store is loaded and not stale');
is(store_md5($restored), $base_md5,
   'restored: the store was carried by the backup, not rebuilt');

# ---------------------------------------------------------------------------
# 2. Point-in-time recovery to the restore point: Frank -> Grace is in,
#    Grace -> Heidi is not, and the store agrees without a rebuild.
# ---------------------------------------------------------------------------
my $pitr = PostgreSQL::Test::Cluster->new('pitr');
$pitr->init_from_backup($primary, 'bkp', has_restoring => 1);
$pitr->append_conf('postgresql.conf', "recovery_target_name = 'mid'");
$pitr->append_conf('postgresql.conf', "recovery_target_action = 'promote'");
$pitr->start;
$pitr->poll_query_until('postgres', 'SELECT NOT pg_is_in_recovery()')
  or die "pitr node did not promote";

is($pitr->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges'), '7',
   'pitr: seven edges as of the restore point (heap)');
my $p_bfs = $pitr->safe_psql('postgres', $bfs_sql);
is($p_bfs, '{1,2,3,4,5,6,7}',
   'pitr: the store shows the edge before the target and not the one after');
is($pitr->safe_psql('postgres', 'SELECT loaded, stale FROM pdb_graph_store_health()'),
   't|f', 'pitr: the store is loaded and not stale');
is(store_md5($pitr), $base_md5,
   'pitr: the store was recovered from base plus journal, not rebuilt');

# The recovered node keeps writing: the journal continues on its own
# timeline after the cut.
$pitr->safe_psql('postgres', q{ SELECT pdb_create_edge(7, 1, 'knows'); });
is($pitr->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges'), '8',
   'pitr: writes after the recovery succeed');
$pitr->restart;
is($pitr->safe_psql('postgres', $bfs_sql), '{1,2,3,4,5,6,7}',
   'pitr: after a restart the store still shows exactly the recovered topology');
is(store_md5($pitr), $base_md5, 'pitr: still the backup\'s base after the restart');

# ---------------------------------------------------------------------------
# 3. A streaming standby reads the topology the primary wrote after the
#    backup, delivered by redo into its own journal.
# ---------------------------------------------------------------------------
my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'bkp', has_streaming => 1);
$standby->start;
my $lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);

is($standby->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges'), '8',
   'standby: eight edges replicated (heap)');
my $s_bfs = $standby->safe_psql('postgres', $bfs_sql);
is($s_bfs, '{1,2,3,4,5,6,7,8}',
   'standby: the store reaches the edges written after the backup');
is($standby->safe_psql('postgres', 'SELECT loaded, stale FROM pdb_graph_store_health()'),
   't|f', 'standby: the store is loaded and not stale');
is(store_md5($standby), $base_md5,
   'standby: the store was carried by the backup and fed by redo, not rebuilt');

# A write on the primary after the standby is up arrives the same way.
$primary->safe_psql('postgres', q{ SELECT pdb_create_edge(8, 1, 'knows'); });
$lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);
is($standby->safe_psql('postgres',
       'SELECT count(*) FROM unnest(pdb_bfs_traversal(8, 1)) AS n'),
   '3', 'standby: a live write reaches the store through redo (8 -> 1 and back)');

# A property version travels the same road: its bytes in the WAL record,
# written by redo into the standby's blob log at the primary's offset.
$primary->safe_psql('postgres', q{
    SELECT pdb_edge_props_write(e.edge_id, '{"via": "redo"}'::jsonb, 1.5)
      FROM pdb_edges e WHERE e.from_node = 8 AND e.to_node = 1;
});
$lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);
is($standby->safe_psql('postgres', q{
       SELECT pdb_edge_props_read(e.edge_id)::text || '|' || pdb_edge_props_weight(e.edge_id)
         FROM pdb_edges e WHERE e.from_node = 8 AND e.to_node = 1
   }), '{"via": "redo"}|1.5',
   'standby: a property version reaches the store through redo');

# And a node's version, the same road.
$primary->safe_psql('postgres',
    "SELECT pdb_node_props_write(8, '{\"via\": \"redo-node\"}'::jsonb)");
$lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);
is($standby->safe_psql('postgres', "SELECT pdb_node_props_read(8)::text"),
   '{"via": "redo-node"}',
   'standby: a node property version reaches the store through redo');

# A standby killed and restarted replays from its last restartpoint.  The
# property records its journal already holds are skipped, not rewritten
# (their bytes are on disk, checked at the restart when redo had not
# flushed them yet), and it answers as before.  Promotion runs the resource
# manager's cleanup, which logs what the restart's replay did.
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 9182000 + g, 'TapRedoS', ARRAY['TapRedoS'], jsonb_build_object('k', g)
      FROM generate_series(1, 200) g;
});
$lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);
my $s_versions_sql = q{
    SELECT count(*) FROM pdb_nodes
     WHERE node_labels @> ARRAY['TapRedoS']
       AND properties ->> 'k' = (node_id - 9182000)::text};
is($standby->safe_psql('postgres', $s_versions_sql), '200',
   'standby: 200 node versions replayed');
my $s_logpos = -s $standby->logfile;
$standby->stop('immediate');
$standby->start;
$primary->wait_for_catchup($standby, 'replay', $lsn);
is($standby->safe_psql('postgres', $s_versions_sql), '200',
   'standby: after a crash and restart, every version reads back');
is($standby->safe_psql('postgres', "SELECT pdb_node_props_read(8)::text"),
   '{"via": "redo-node"}',
   'standby: after a crash and restart, node 8 reads its last version');
$standby->promote;
my ($s_props, $s_held, $s_writes) = slurp_file($standby->logfile, $s_logpos)
    =~ /CSR redo: (\d+) property records, (\d+) already journaled, (\d+) blob writes/;
ok(defined $s_props && $s_props > 0 && $s_held == $s_props && $s_writes == 0,
   'standby: the restart replayed ' . ($s_props // 'no') .
   ' property records, all held by its journal, and rewrote no blob bytes');

$standby->stop;
$pitr->stop;
$restored->stop;

# ---------------------------------------------------------------------------
# 4. A minor fold records the journal position it consumed in its segment,
#    so a replay after a restart does not apply the folded entries again
#    (the segment and the journal would otherwise both carry them).
# ---------------------------------------------------------------------------
$primary->append_conf('postgresql.conf', "plexaridb.segmented_store = on");
$primary->restart;
$primary->safe_psql('postgres', q{
    SELECT pdb_create_edge(2, 8, 'knows');
    SELECT pdb_create_edge(3, 8, 'knows');
});
my $fold_bfs = $primary->safe_psql('postgres',
    'SELECT array_agg(n ORDER BY n) FROM unnest(pdb_bfs_traversal(8, 1)) AS n');
is($fold_bfs, '{1,2,3,7,8}', 'primary: the two new edges are reachable before the fold');
my $folded = $primary->safe_psql('postgres', 'SELECT pdb_graph_store_minor_fold()');
ok($folded > 0, "primary: a minor fold consumed $folded delta entries into a segment");
like($primary->safe_psql('postgres', 'SELECT pdb_graph_store_info()'),
     qr/delta_pending=0/, 'primary: the delta is empty after the fold');
$primary->restart;
is($primary->safe_psql('postgres',
       'SELECT array_agg(n ORDER BY n) FROM unnest(pdb_bfs_traversal(8, 1)) AS n'),
   '{1,2,3,7,8}', 'primary: after a restart the folded edges read once, from the segment');
like($primary->safe_psql('postgres', 'SELECT pdb_graph_store_info()'),
     qr/delta_pending=0/,
     'primary: the replay after the restart did not re-apply the folded entries');
is($primary->safe_psql('postgres', 'SELECT pdb_graph_store_minor_fold()'), '0',
   'primary: nothing is left to fold');

# ---------------------------------------------------------------------------
# 5. The bulk loaders' node staging is a logged heap: rows staged before a
#    crash survive it, and the next build takes them in and empties it.  The
#    nodes are read through pdb_nodes, the store's node set.
# ---------------------------------------------------------------------------
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes_staging (node_id, node_type, properties, node_labels) VALUES
        (9180001, 'TapStaged', '{"k": 1}', ARRAY['TapStaged']),
        (9180002, 'TapStaged', '{"k": 2}', ARRAY['TapStaged']);
});
$primary->kill9;
start_after_crash($primary);
is($primary->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes_staging'), '2',
   'primary: rows staged before a crash survive it');
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($primary->safe_psql('postgres',
       "SELECT string_agg(node_id || ':' || (properties ->> 'k'), ',' ORDER BY node_id)
          FROM pdb_nodes WHERE node_id IN (9180001, 9180002)"),
   '9180001:1,9180002:2', 'primary: the next build takes the staged nodes in');
is($primary->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes_staging'), '0',
   'primary: and empties the staging');

# ---------------------------------------------------------------------------
# 6. Crash recovery replays the store's property records as fast as it reads
#    the WAL.  A record whose journal entry is already on disk was preceded
#    by its bytes' flush, so redo skips it instead of rewriting and
#    fsyncing the bytes one record at a time.  Every node reads back its
#    last version.  The commits flush the journal themselves: left to the
#    store flusher, entries past its last flush are cut at the restart and
#    redo writes them again (035_store_durable_point.pl, 036_store_flusher.pl).
# ---------------------------------------------------------------------------
$primary->safe_psql('postgres', q{
    SET plexaridb.csr_journal_flush_at_commit = on;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 9181000 + g, 'TapRedo', ARRAY['TapRedo'], jsonb_build_object('k', g, 'v', 1)
      FROM generate_series(1, 300) g;
});
$primary->safe_psql('postgres', q{
    SET plexaridb.csr_journal_flush_at_commit = on;
    UPDATE pdb_nodes SET properties = properties || '{"v": 2}'::jsonb
     WHERE node_labels @> ARRAY['TapRedo'] AND node_id <= 9181150;
});
my $p_logpos = -s $primary->logfile;
$primary->kill9;
start_after_crash($primary);
my ($p_props, $p_held, $p_writes) = slurp_file($primary->logfile, $p_logpos)
    =~ /CSR redo: (\d+) property records, (\d+) already journaled, (\d+) blob writes/;
ok(defined $p_props && $p_props >= 450 && $p_held == $p_props && $p_writes == 0,
   'primary: crash recovery replayed ' . ($p_props // 'no') .
   ' property records, all held by the journal, and rewrote no blob bytes');
is($primary->safe_psql('postgres', q{
       SELECT count(*) FROM pdb_nodes
        WHERE node_labels @> ARRAY['TapRedo']
          AND properties ->> 'k' = (node_id - 9181000)::text
          AND properties ->> 'v' = CASE WHEN node_id <= 9181150 THEN '2' ELSE '1' END}),
   '300', 'primary: after the crash every node reads back its last version');

# ---------------------------------------------------------------------------
# 7. A standby's redo writes property bytes and journal entries without a
#    flush per record, and flushes them at a cadence.  A side file says
#    whether redo has written since its last flush, and a restart after a
#    crash reads back the bytes of every entry written since.  The cadence
#    is set out of reach here, so every write stays unflushed until the
#    test acts.  What an OS crash leaves behind is simulated by zeroing a
#    record under an entry the journal holds: a record whose writeback
#    never happened reads back as zeros.
# ---------------------------------------------------------------------------
my $dboid = $primary->safe_psql('postgres',
    "SELECT oid FROM pg_database WHERE datname = 'postgres'");
$primary->backup('bkp7');
my $s7 = PostgreSQL::Test::Cluster->new('standby7');
$s7->init_from_backup($primary, 'bkp7', has_streaming => 1);
$s7->append_conf('postgresql.conf', "plexaridb.csr_redo_flush_records = 100000000");
$s7->append_conf('postgresql.conf', "plexaridb.csr_redo_flush_ms = 3600000");
$s7->start;

my $count_sql = sub {
    my ($label, $base) = @_;
    return qq{SELECT count(*) FROM pdb_nodes WHERE node_labels \@> ARRAY['$label']
               AND properties ->> 'k' = (node_id - $base)::text};
};
my $write50 = sub {
    my ($label, $base) = @_;
    $primary->safe_psql('postgres', qq{
        INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
        SELECT $base + g, '$label', ARRAY['$label'], jsonb_build_object('k', g)
          FROM generate_series(1, 50) g});
    $primary->wait_for_catchup($s7, 'replay', $primary->lsn('insert'));
};
# A restartpoint on the standby past everything replayed so far, with no
# store record after it: nothing gives redo a chance to flush.
my $restartpoint = sub {
    $primary->safe_psql('postgres', 'CHECKPOINT');
    $primary->wait_for_catchup($s7, 'replay', $primary->lsn('insert'));
    $s7->safe_psql('postgres', 'CHECKPOINT');
};
my $entry_of = sub {
    my ($id) = @_;
    my @m = grep { $_->{id} == $id && ($_->{op} == 4 || $_->{op} == 6) && $_->{to} >= 0 }
            journal_entries($s7, $dboid);
    return $m[-1];
};
my $restart_after_crash = sub {
    my ($zero_id) = @_;
    $s7->stop('immediate');
    if (defined $zero_id)
    {
        my $e = $entry_of->($zero_id);
        die "no journal entry names the bytes of node $zero_id" unless $e;
        zero_blob_record($s7, $dboid, $e->{seq}, $e->{to});
    }
    my $pos = -s $s7->logfile;
    $s7->start;
    $primary->wait_for_catchup($s7, 'replay', $primary->lsn('insert'));
    return slurp_file($s7->logfile, $pos);
};

# (a) The zeroed record lies after where the recovery starts: the journal
#     is cut there and the WAL refills it.
$write50->('TapRedoF', 9183000);
ok(redo_mark_dirty($s7, $dboid),
   'standby7: the side file says redo has written since its last flush');
my $log7 = $restart_after_crash->(9183025);
like($log7, qr/cut at entry \d+, whose property bytes .* did not survive/,
     'standby7: the restart cut the journal at the zeroed record');
like($log7, qr/the cut is refilled from WAL/,
     'standby7: the recovery starts before the cut, so the WAL refills it');
is($s7->safe_psql('postgres', $count_sql->('TapRedoF', 9183000)), '50',
   'standby7: every node reads back, the zeroed one rewritten by redo');

# (b) A crash of PostgreSQL alone, with a restartpoint past the unflushed
#     writes: the page cache kept them, the boot id says so, and nothing is
#     lost or marked broken.
$write50->('TapRedoG', 9184000);
$restartpoint->();
ok(redo_mark_dirty($s7, $dboid),
   'standby7: the writes are still unflushed after the restartpoint');
$log7 = $restart_after_crash->(undef);
like($log7, qr/redo had written since its last flush .*the same boot.*every one held/,
     'standby7: the restart checked the window, in the same boot, and every entry held');
unlike($log7, qr/lost entries the WAL cannot refill/,
       'standby7: nothing is marked lost after a crash of PostgreSQL alone');
is($s7->safe_psql('postgres', $count_sql->('TapRedoG', 9184000)), '50',
   'standby7: every node written before the restartpoint reads back');

# (c) A clean shutdown flushes on the way out.
$write50->('TapRedoH', 9185000);
ok(redo_mark_dirty($s7, $dboid), 'standby7: unflushed writes before a clean shutdown');
$s7->stop('fast');
ok(!redo_mark_dirty($s7, $dboid),
   'standby7: a clean shutdown flushed them; the side file says clean');
$s7->start;
$primary->wait_for_catchup($s7, 'replay', $primary->lsn('insert'));

# (d) An idle standby flushes within plexaridb.csr_redo_flush_ms of its
#     first unflushed write, though no record follows to trigger it: the
#     startup process's idle timer.  Without it the writes would stay
#     unflushed until the next record, and a restartpoint would pass them.
my $set_flush_ms = sub {
    my ($ms) = @_;
    $s7->append_conf('postgresql.conf', "plexaridb.csr_redo_flush_ms = $ms");
    $s7->reload;
    $s7->poll_query_until('postgres',
        "SELECT current_setting('plexaridb.csr_redo_flush_ms')::interval = interval '$ms milliseconds'")
        or die "the reload did not take";
    sleep(1);                   # the startup process reads it on its next loop
};
$set_flush_ms->(3000);
$write50->('TapRedoK', 9187000);
ok(redo_mark_dirty($s7, $dboid), 'standby7: the writes are unflushed right after replay');
my $idle_clean = 0;
for (1 .. 75)
{
    if (!redo_mark_dirty($s7, $dboid)) { $idle_clean = 1; last; }
    select(undef, undef, undef, 0.2);
}
ok($idle_clean,
   'standby7: the idle standby flushed them within the interval, with no record after them');
is($s7->safe_psql('postgres', $count_sql->('TapRedoK', 9187000)), '50',
   'standby7: and every node reads back');
$set_flush_ms->(3600000);

# (e) The zeroed record lies before where the recovery starts: that WAL may
#     be gone, so the journal is marked broken and the zeroed bytes are
#     never served.
$write50->('TapRedoJ', 9186000);
$restartpoint->();
$log7 = $restart_after_crash->(9186025);
like($log7, qr/a cut the WAL cannot refill/,
     'standby7: the cut lies before where the recovery starts');
like($log7, qr/lost entries the WAL cannot refill/,
     'standby7: the journal is marked broken');
ok(scalar(glob($s7->data_dir . "/pdb_csr/plexaridb_graph_store_${dboid}_1.delta.broken")),
   'standby7: the broken marker is on disk');
my ($r7, $out7, $err7) = $s7->psql('postgres', $count_sql->('TapRedoJ', 9186000));
ok($r7 != 0 || $out7 eq '50',
   'standby7: the zeroed bytes are never served ('
   . ($r7 != 0 ? 'the read refuses' : "the read answers $out7 of 50") . ')');
like($err7 // '', qr/the CSR journal is marked broken \(redo lost entries the WAL cannot refill\).*Re-seed the standby/s,
     'standby7: the refusal names the broken journal, its reason, and the remedy');
$s7->stop;

$primary->stop;

done_testing();
