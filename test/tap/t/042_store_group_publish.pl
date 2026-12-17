# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 042_store_group_publish.pl — one commit publishes for those behind it.
#
# Commits that reach the store together are published by one of them
# (plexaridb.csr_group_publish): the others hand their entries over and
# sleep until it answers.  plexaridb.csr_group_publish_delay holds the
# first one back before it takes the store's lock, which is how each case
# here puts a second commit behind it.  So:
#
#   1. a commit alone publishes for nobody; one that arrives while another
#      waits is published by it, and both relationships are there;
#   2. a commit too large for the hand-over, and one with the switch off,
#      publish for themselves beside a waiting one;
#   3. two commits in one group that named the same relationship id: the
#      first keeps it, the second is refused;
#   4. the commit that published for another fails afterwards (a
#      serialization failure, raised after the publish): its own
#      relationship is gone and the other's stays, on the primary and on a
#      standby, whose entries come from the WAL records alone -- each
#      record names the transaction that wrote the change, not the one
#      that inserted the record;
#   5. a commit whose only WAL was inserted for it is flushed before it
#      returns: it survives a crash, with the commit that published it
#      under synchronous_commit = off;
#   6. a commit lost in a crash after its group's records were flushed
#      stays lost: recovery learns its xid from those records, so no later
#      transaction is given it;
#   7. sixteen writers, then a crash: every relationship committed is
#      there with its properties, and some of the commits were grouped.
#
# PostgreSQL 15 and later (the store's WAL records).

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;
use FindBin;
use lib "$FindBin::RealBin/../perl";
use StartAfterCrash;

my $primary = PostgreSQL::Test::Cluster->new('group_primary');
$primary->init(allows_streaming => 1);
# The WAL writer stays out of case 5: nothing but a commit's own flush
# makes its record durable there.
$primary->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
wal_writer_delay = 10s
max_connections = 40
});
$primary->start;
$primary->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$primary->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
$primary->safe_psql('postgres', q{
    SELECT pdb_create_node(g, 'TapGrp', jsonb_build_object('k', g)) FROM generate_series(1, 40) g;
    CREATE TABLE tap_ssi (k int PRIMARY KEY, v int);
    INSERT INTO tap_ssi VALUES (1, 0), (2, 0);
    CREATE TABLE tap_grp_seen (c int, grouped bigint);
});
# A relationship type's first use holds a lock to the end of its
# transaction, which would keep a second commit from arriving behind a
# waiting one: every type below exists before its case (from node 39, which
# no case writes from and no count reads).
$primary->safe_psql('postgres', q{
    SELECT pdb_create_edge(39, 40, 'TapGrp' || t)
      FROM unnest(ARRAY['Alone','A1','Big','Off','B1','X','A4','B4','A5','B5','P']) t;
});

$primary->backup('bkp');
my $standby = PostgreSQL::Test::Cluster->new('group_standby');
$standby->init_from_backup($primary, 'bkp', has_streaming => 1);
$standby->start;

my $edges = sub {
    my ($node, $type) = @_;
    return $node->safe_psql('postgres',
        "SELECT count(*) FROM pdb_edges WHERE edge_type = '$type' AND from_node <> 39");
};
# The last line a script printed: its counters, after what its statements
# returned.
my $run = sub {
    my @lines = split /\n/, $primary->safe_psql('postgres', $_[0]);
    return $lines[-1];
};

# A session whose COMMIT waits before it publishes: begun with $sql, its
# COMMIT sent and seen waiting.  The caller reads its outcome with finish().
my $lead = sub {
    my ($sql, $set) = @_;
    my $s = $primary->background_psql('postgres', on_error_stop => 0);

    $s->query_safe('SET plexaridb.csr_group_publish_delay = 3000000');
    $s->query_safe($set) if defined $set;
    $s->query_safe($sql);
    $s->query_until(qr/committing/, "\\echo committing\nCOMMIT;\n");
    $primary->poll_query_until('postgres', q{
        SELECT count(*) = 1 FROM pg_stat_activity
         WHERE wait_event_type = 'Extension' AND query LIKE 'COMMIT%'})
      or die 'the leading commit never waited';
    return $s;
};
# The leader's commit over: what it printed to stderr, and its counters.
my $finish = sub {
    my ($s) = @_;
    my $led = $s->query('SELECT group_led FROM pdb_store_publish_stats()');
    my $err = $s->{stderr};

    $s->{stderr} = '';
    $s->quit;
    return ($led, $err);
};
my $member_stats = q{SELECT publishes || ' ' || group_joined || ' ' || group_led FROM pdb_store_publish_stats()};

# ---------------------------------------------------------------------------
# 1 and 2. Alone, grouped, too large, switched off.
# ---------------------------------------------------------------------------
is($run->(qq{
        BEGIN; SELECT pdb_create_edge(1, 2, 'TapGrpAlone'); COMMIT;
        $member_stats;}),
   '1 0 0', 'a commit alone publishes for itself and nobody else');

{
    my $a = $lead->(q{BEGIN; SELECT pdb_create_edge(1, 2, 'TapGrpA1');});

    is($run->(qq{
            BEGIN; SELECT pdb_create_edge(1, 2, 'TapGrpBig') FROM generate_series(1, 40); COMMIT;
            $member_stats;}),
       '1 0 0', 'a commit too large to hand over publishes for itself');
    is($run->(qq{
            SET plexaridb.csr_group_publish = off;
            BEGIN; SELECT pdb_create_edge(1, 2, 'TapGrpOff'); COMMIT;
            $member_stats;}),
       '1 0 0', 'with the switch off a commit publishes for itself');
    is($run->(qq{
            BEGIN; SELECT pdb_create_edge(3, 4, 'TapGrpB1', '{"w": 7}'); COMMIT;
            $member_stats;}),
       '1 1 0', 'a commit behind a waiting one is published by it');

    my ($led, $err) = $finish->($a);
    is($err, '', 'the leading commit succeeded');
    is($led, '1', 'the leading commit published for one other');
}
is($edges->($primary, 'TapGrpA1'), '1', 'the leader\'s relationship is there');
is($primary->safe_psql('postgres',
        q{SELECT count(*) FROM pdb_edges WHERE edge_type = 'TapGrpB1' AND (properties->>'w')::int = 7}),
   '1', 'the member\'s relationship is there with its properties');
is($edges->($primary, 'TapGrpBig'), '40', 'the large commit\'s relationships are there');
is($edges->($primary, 'TapGrpOff'), '1', 'the switched-off commit\'s relationship is there');

# ---------------------------------------------------------------------------
# 3. One id, two commits, one group.
# ---------------------------------------------------------------------------
{
    my $a = $lead->(q{BEGIN;
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (900001, 1, 2, 'TapGrpX');});
    my ($rc, $out, $berr) = $primary->psql('postgres', q{
        BEGIN;
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES (900001, 3, 4, 'TapGrpX');
        COMMIT;}, on_error_stop => 1);

    like($berr, qr/duplicate key value violates edge identity/,
         'the second commit of one id in a group is refused');
    my ($led, $err) = $finish->($a);
    is($err, '', 'the first commit of the id succeeded');
}
is($primary->safe_psql('postgres',
        q{SELECT string_agg(from_node::text, ',') FROM pdb_edges WHERE edge_id = 900001}),
   '1', 'the id is held once, by the first');

# ---------------------------------------------------------------------------
# 4. The leader fails after it published for another.
# ---------------------------------------------------------------------------
{
    my $a = $lead->(q{BEGIN ISOLATION LEVEL SERIALIZABLE;
        SELECT v FROM tap_ssi WHERE k = 1;
        UPDATE tap_ssi SET v = 1 WHERE k = 2;
        SELECT pdb_create_edge(5, 6, 'TapGrpA4');});
    # Never reached: the leader is already committing.  The commit below
    # runs beside it and dooms it, which its commit learns after its
    # publish.
    $primary->safe_psql('postgres', q{
        BEGIN ISOLATION LEVEL SERIALIZABLE;
        SELECT v FROM tap_ssi WHERE k = 2;
        UPDATE tap_ssi SET v = 1 WHERE k = 1;
        COMMIT;});
    is($run->(qq{
            BEGIN; SELECT pdb_create_edge(7, 8, 'TapGrpB4', '{"w": 9}'); COMMIT;
            $member_stats;}),
       '1 1 0', 'a commit joins the leader that will fail');

    my ($led, $err) = $finish->($a);
    like($err, qr/could not serialize access/, 'the leader fails after its publish');
}
is($edges->($primary, 'TapGrpA4'), '0', 'primary: the failed leader\'s relationship is gone');
is($edges->($primary, 'TapGrpB4'), '1', 'primary: the relationship it published for another stays');

$primary->wait_for_catchup($standby, 'replay', $primary->lsn('flush'));
is($edges->($standby, 'TapGrpB1'), '1', 'standby: a member\'s relationship');
is($edges->($standby, 'TapGrpA1'), '1', 'standby: its leader\'s relationship');
is($edges->($standby, 'TapGrpA4'), '0', 'standby: the failed leader\'s relationship is gone');
is($standby->safe_psql('postgres',
        q{SELECT count(*) FROM pdb_edges WHERE edge_type = 'TapGrpB4' AND (properties->>'w')::int = 9}),
   '1', 'standby: the relationship the failed leader published for another stays');
$standby->stop;

# ---------------------------------------------------------------------------
# 5. A member's commit is flushed.
# ---------------------------------------------------------------------------
{
    # Setting a relationship's properties stages a change and inserts no
    # WAL of the session's own ahead of its commit record.
    my $b = $primary->background_psql('postgres');
    $b->query_safe(q{SELECT pdb_create_edge(11, 12, 'TapGrpB5')});
    $b->query_safe(q{UPDATE pdb_edges SET properties = '{"w": 4}' WHERE from_node = 11 AND edge_type = 'TapGrpB5'});

    my $a = $lead->(q{BEGIN; SELECT pdb_create_edge(9, 10, 'TapGrpA5');},
                    'SET synchronous_commit = off');

    # The position read is the cluster's, and a background process can
    # insert a record of its own between the two readings.  A change that
    # inserted WAL itself would move the position in every round, so one
    # round that leaves it still shows that the change inserts none.
    $b->query_safe('BEGIN');
    my $moved;
    for my $round (1 .. 5) {
        $b->query_safe(q{SELECT pg_current_wal_insert_lsn() AS before \gset
            UPDATE pdb_edges SET properties = '{"w": 5}' WHERE from_node = 11 AND edge_type = 'TapGrpB5';});
        $moved = $b->query_safe(q{SELECT pg_current_wal_insert_lsn() - :'before'});
        last if $moved eq '0';
    }
    is($moved, '0', 'a change of properties inserts no WAL before its commit');
    $b->query_safe('COMMIT');
    is($b->query_safe($member_stats), '3 1 0', 'and its commit joins');
    $primary->stop('immediate');
    $a->{run}->kill_kill;
    $b->{run}->kill_kill;
}
start_after_crash($primary);
is($primary->safe_psql('postgres',
        q{SELECT properties->>'w' FROM pdb_edges WHERE edge_type = 'TapGrpB5' AND from_node = 11}),
   '5', 'the member\'s commit survives a crash');

# ---------------------------------------------------------------------------
# 6. A member's xid is not handed out again.
# ---------------------------------------------------------------------------
# The leader's commit flushes the journal (and the WAL before it) itself;
# neither commit waits for its commit record.  The crash then normally
# loses the member's commit record while its journal entry and the group's
# WAL records are on disk -- records the leader inserted, so the member's
# xid is in no record header.  Recovery has to learn it from the record's
# body, or the next transaction takes it, commits, and the entry is read
# as committed.
my ($member_xid, $member_kept);
{
    my $b = $primary->background_psql('postgres');
    $b->query_safe('SET synchronous_commit = off');
    $b->query_safe(q{UPDATE pdb_edges SET properties = '{"w": 6}' WHERE from_node = 11 AND edge_type = 'TapGrpB5'});

    my $a = $lead->(q{BEGIN; SELECT pdb_create_edge(9, 10, 'TapGrpA5');},
                    'SET synchronous_commit = off; SET plexaridb.csr_journal_flush_at_commit = on');

    $b->query_safe(q{BEGIN;
        UPDATE pdb_edges SET properties = '{"w": 7}' WHERE from_node = 11 AND edge_type = 'TapGrpB5';});
    $member_xid = $b->query_safe('SELECT pg_current_xact_id()');
    $b->query_safe('COMMIT');
    is($b->query_safe(q{SELECT group_joined FROM pdb_store_publish_stats()}), '1',
       'a change of properties joins a leader that flushes the journal');
    $primary->stop('immediate');
    $a->{run}->kill_kill;
    $b->{run}->kill_kill;
}
start_after_crash($primary);
{
    # 'committed' when the commit record reached the disk after all; an
    # error when recovery never heard of the xid.
    my ($rc, $status) = $primary->psql('postgres',
        "SELECT pg_xact_status('$member_xid'::xid8)");

    $member_kept = defined $status && $status eq 'committed';
    note("the member's commit record was flushed before the crash: this run "
         . 'does not show what recovery does with a lost one') if $member_kept;
    isnt($rc == 0 ? $status : 'unknown to recovery', 'unknown to recovery',
         'recovery knows the member\'s xid from the group\'s records');
}
# The next transactions to take an xid.
$primary->safe_psql('postgres', 'INSERT INTO tap_ssi VALUES (3, 0)');
$primary->safe_psql('postgres', 'INSERT INTO tap_ssi VALUES (4, 0)');
is($primary->safe_psql('postgres',
        q{SELECT properties->>'w' FROM pdb_edges WHERE edge_type = 'TapGrpB5' AND from_node = 11}),
   $member_kept ? '7' : '6',
   'a member\'s change is there only if its commit is, whoever commits next');

# ---------------------------------------------------------------------------
# 7. Many writers, then a crash.
# ---------------------------------------------------------------------------
{
    local $ENV{PGOPTIONS} = '-c plexaridb.csr_group_publish_delay=500';
    $primary->pgbench('--no-vacuum --client=16 --jobs=4 --transactions=50', 0,
        [qr{processed: 800/800}], [qr{^$}], 'sixteen writers',
        { 'tap_group_writers' => q{\set a random(1, 38)
BEGIN;
SELECT pdb_create_edge(:a, :a + 1, 'TapGrpP', jsonb_build_object('c', :client_id));
COMMIT;
INSERT INTO tap_grp_seen SELECT :client_id, group_joined + group_led FROM pdb_store_publish_stats();
} });
}
cmp_ok($primary->safe_psql('postgres', 'SELECT max(grouped) FROM tap_grp_seen'),
       '>', 0, 'some of the commits were grouped');
$primary->stop('immediate');
start_after_crash($primary);
is($primary->safe_psql('postgres',
        q{SELECT count(*) FROM pdb_edges WHERE edge_type = 'TapGrpP' AND properties ? 'c'}),
   '800', 'every relationship committed is there with its properties after a crash');

$primary->stop;
done_testing();
