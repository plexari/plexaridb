# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 086_promoted_session_segment.pl -- a session opened on a standby writes to
# the journal's newest segment once the standby is promoted.
#
# A backend remembers the number of the journal's active segment and trusts
# it while the next number has no file.  On a primary every roll goes to the
# next number.  Replay can pass over numbers: a standby that lost its newest
# segments makes the segment the primary's next roll record names.  A session
# that read the store before that roll, and was still open at the promotion,
# must not go on with the segment it remembered: what it appended there would
# lie before the position of the next base, and the build of that base would
# leave the relationship out.
#
# The roll across the missing numbers is a TRUNCATE's, which empties the
# standby's store as it does the primary's, so the store is whole afterwards
# and lacks nothing the lost segments held.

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
    SELECT i, 'TapPromote', ARRAY['TapPromote'] FROM generate_series(986001, 986009) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (986001, 986002, 'TAP_PROMOTE');
});
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

my $db_oid = $primary->safe_psql('postgres',
    "SELECT oid FROM pg_database WHERE datname = 'postgres'");
my $journal = "plexaridb_graph_store_${db_oid}_1.delta";

$primary->backup('bkp');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'bkp', has_streaming => 1);
$standby->start;

sub segments
{
    my ($node) = @_;
    return sort grep { /\Q$journal\E\.\d{8}$/ } glob($node->data_dir . '/pdb_csr/*');
}

# Each segment's number and size, to tell which one a write went to.
sub sizes
{
    return { map { basename($_) =~ /(\d{8})$/ ? ($1 => -s $_) : () } segments($standby) };
}

sub caught_up
{
    $primary->wait_for_catchup($standby, 'replay', $primary->lsn('insert'));
}

my $edges_sql = q{
    SELECT coalesce(string_agg(from_node || '>' || to_node, ' ' ORDER BY from_node, to_node), '')
      FROM pdb_edges_topology WHERE from_node BETWEEN 986000 AND 986999};

# Two rolls by size, then the standby loses the two segments they made, with
# its restartpoint past them.
for my $i (1 .. 2)
{
    $primary->safe_psql('postgres', qq{
        INSERT INTO pdb_edges (from_node, to_node, edge_type)
        SELECT 986003, 986004, 'TAP_PROMOTE_FILL_$i' FROM generate_series(1, 40000)});
}
$primary->safe_psql('postgres', 'CHECKPOINT');
caught_up();
$standby->safe_psql('postgres', 'CHECKPOINT');
$standby->stop;
my @segs = segments($standby);
cmp_ok(scalar(@segs), '>=', 3, 'fixture: the standby has two segments to lose and one to keep');
unlink($segs[-1], $segs[-2]) == 2 or die "unlink: $!";
$standby->start;

# The session reads the store, and so learns the active segment, while the
# standby still has only the older ones.
my $session = $standby->background_psql('postgres');
$session->query_safe($edges_sql);

$primary->safe_psql('postgres', 'TRUNCATE pdb_nodes');
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT i, 'TapPromote', ARRAY['TapPromote'] FROM generate_series(986001, 986009) i;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    VALUES (986001, 986002, 'TAP_PROMOTE');
});
caught_up();
ok($standby->log_contains('rolls to segment'),
   'fixture: the standby rolled across the numbers it lost');
is($standby->safe_psql('postgres', $edges_sql), '986001>986002',
   'fixture: its store is whole after the TRUNCATE');
is($session->query_safe($edges_sql), '986001>986002',
   'the session opened before the roll reads what a new one reads');

$standby->promote;
$primary->stop;

# What a write by the given means does to the segments: the numbers of those
# that grew.
sub grew
{
    my ($write) = @_;
    my $before = sizes();
    $write->();
    my $after = sizes();
    return join(' ', grep { $after->{$_} > ($before->{$_} // 0) } sort keys %$after);
}
my $newest = (sort keys %{sizes()})[-1];

is(grew(sub {
       $standby->safe_psql('postgres',
           "INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (986002, 986003, 'TAP_PROMOTE')");
   }), $newest, 'a new session writes to the newest segment');
is(grew(sub {
       $session->query_safe(
           "INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (986003, 986004, 'TAP_PROMOTE')");
   }), $newest, 'the session opened on the standby writes to the newest segment');
is(grew(sub {
       $standby->safe_psql('postgres',
           "INSERT INTO pdb_edges (from_node, to_node, edge_type) VALUES (986004, 986005, 'TAP_PROMOTE')");
   }), $newest, 'and so does a new session after it');
$session->quit;

my $all = '986001>986002 986002>986003 986003>986004 986004>986005';
is($standby->safe_psql('postgres', $edges_sql), $all,
   'every committed relationship is read');
$standby->restart;
is($standby->safe_psql('postgres', $edges_sql), $all,
   'and read after a restart, from the journal alone');
$standby->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($standby->safe_psql('postgres', $edges_sql), $all,
   'and a build keeps every one');

$standby->stop;
done_testing();
