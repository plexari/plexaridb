# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A TRUNCATE of pdb_nodes while another session rebuilds the graph store
# leaves the graph empty.
#
# A build reads the whole graph, writes a new base file and puts it in
# place at the end.  A TRUNCATE that empties the store between the two must
# not be undone by that file.  Nor may the build take away the floor the
# TRUNCATE left, the journal position an empty store starts from: without
# it the next build reads the journal from before the TRUNCATE.
#
# plexaridb.debug_store_pause holds the build once it has read the nodes,
# or once it has written its file, and the TRUNCATE between its floor and
# the removal of the old base.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('truncate_beside_build');
$node->init(allows_streaming => 1);
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# No janitor: the builds below are the test's own.
$node->append_conf('postgresql.conf', 'plexaridb.csr_janitor_enabled = off');
# No vacuum either: its replay could wait for the standby's paused build.
$node->append_conf('postgresql.conf', 'autovacuum = off');
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public, pg_catalog');

my %point = (truncate => 4, rename => 5, nodes_read => 12);
my $graph = 'SELECT (SELECT count(*) FROM pdb_nodes), (SELECT count(*) FROM pdb_edges)';

# A session that waits at a pause point, and the one that holds it there.
my $hold = sub {
    my ($what) = @_;
    my $h = $node->background_psql('postgres');
    $h->query_safe("SELECT pg_advisory_lock(x'5044425041555345'::bigint + $point{$what})");
    return $h;
};
my $start = sub {
    my ($what, $sql) = @_;
    my $s = $node->background_psql('postgres', on_error_stop => 0);
    my $pid = $s->query_safe('SELECT pg_backend_pid()');
    $s->query_safe("SET plexaridb.debug_store_pause = '$what'");
    $s->query_until(qr/started/, "\\echo started\n$sql;\n\\echo ended\n");
    return ($s, $pid);
};
my $paused = sub {
    my ($pid) = @_;
    $node->poll_query_until('postgres',
        "SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $pid")
      or die 'a session never reached its pause';
};

# The third build has read everything and written its file.  It runs in a
# REPEATABLE READ transaction, where it does not compact the count store,
# whose lock would keep the TRUNCATE from getting so far.
for (['nodes_read', 0, 'emptied the store'],
     ['nodes_read', 1, 'is about to empty the store'],
     ['rename', 1, 'is about to empty the store, beside a written base,'])
{
    my ($at, $between, $case) = @$_;
    my $build = 'SELECT pdb_graph_store_build()';
    $build = "BEGIN ISOLATION LEVEL REPEATABLE READ; $build; COMMIT" if $at eq 'rename';

    $node->safe_psql('postgres', q{
        SELECT count(pdb_create_node(i, 'T', '{}')) FROM generate_series(1, 200) i;
        SELECT count(pdb_create_edge(i, i + 1, 'T', '{}')) FROM generate_series(1, 100) i;
        SELECT pdb_graph_store_build();
        SELECT pdb_create_node(201, 'T', '{}')});

    my $build_held = $hold->($at);
    my ($builder, $bpid) = $start->($at, $build);
    $paused->($bpid);

    my $truncate_held = $between ? $hold->('truncate') : undef;
    my ($truncater, $tpid) = $start->($between ? 'truncate' : 'off', 'TRUNCATE pdb_nodes CASCADE');
    if ($between)
    {
        $paused->($tpid);
    }
    else
    {
        # Done, or waiting for the build's transaction with the store empty.
        $node->poll_query_until('postgres', qq{
            SELECT state = 'idle' OR wait_event_type = 'Lock'
            FROM pg_stat_activity WHERE pid = $tpid}) or die 'the TRUNCATE neither ended nor waited';
    }

    $build_held->quit;
    # The build ends by itself: nothing it still needs is held, or it waits
    # for the TRUNCATE, which is let go next.
    $node->poll_query_until('postgres', qq{
        SELECT state <> 'active' OR wait_event_type = 'Lock'
        FROM pg_stat_activity WHERE pid = $bpid}) or die 'the build neither ended nor waited';
    $truncate_held->quit if $between;

    $truncater->query_until(qr/ended/, '');
    unlike($truncater->{stderr}, qr/ERROR/, "a TRUNCATE that $case beside a build succeeds");
    $builder->query_until(qr/ended/, '');
    like($builder->{stderr}, qr/the graph store was emptied while this build ran/, 'the build says why it gave up');
    $_->quit for ($builder, $truncater);

    is($node->safe_psql('postgres', $graph), '0|0', 'the graph is empty');
    $node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
    is($node->safe_psql('postgres', $graph), '0|0', 'after the next build too');
    $node->restart;
    is($node->safe_psql('postgres', $graph), '0|0', 'and after a restart');
    $node->safe_psql('postgres', q{
        SELECT pdb_create_node(1, 'T', '{}'), pdb_create_node(2, 'T', '{}'); SELECT pdb_create_edge(1, 2, 'T', '{}')});
    $node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
    is($node->safe_psql('postgres', $graph), '2|1', 'what is written afterwards is there');
    $node->safe_psql('postgres', 'TRUNCATE pdb_nodes CASCADE');
}

# A build that begins while a TRUNCATE is between its floor and the removal of
# the old base.  It reads from that base across the roll the TRUNCATE made, and
# the file before the roll is not short of anything.
{
    $node->safe_psql('postgres', q{
        SELECT count(pdb_create_node(i, 'T', '{}')) FROM generate_series(1, 20) i;
        SELECT pdb_graph_store_build();
        SELECT count(pdb_create_node(i, 'T', '{}')) FROM generate_series(21, 30) i});
    my $truncate_held = $hold->('truncate');
    my ($truncater, $tpid) = $start->('truncate', 'TRUNCATE pdb_nodes CASCADE');
    $paused->($tpid);
    my ($builder, $bpid) = $start->('off', 'SELECT pdb_graph_store_build()');
    $node->poll_query_until('postgres', qq{
        SELECT state <> 'active' OR wait_event_type = 'Lock'
        FROM pg_stat_activity WHERE pid = $bpid}) or die 'the build neither ended nor waited';
    $truncate_held->quit;
    $_->query_until(qr/ended/, '') for ($truncater, $builder);
    unlike($truncater->{stderr}, qr/ERROR/, 'a TRUNCATE succeeds beside a build that began in it');
    unlike($builder->{stderr}, qr/damaged/, 'which takes no whole journal for a damaged one');
    $_->quit for ($truncater, $builder);
    is($node->safe_psql('postgres', $graph), '0|0', 'and the graph is empty');
}

# A standby's own build, beside the replay of the primary's TRUNCATE.  The
# replay is over when the build goes on.  That replay moves its count
# before it writes the floor, for a build that ends in between, is
# check-store-truncate-order.sh's to hold: no pause point stops the replay.
{
    $node->safe_psql('postgres', q{
        SELECT count(pdb_create_node(i, 'T', '{}')) FROM generate_series(1, 50) i;
        SELECT count(pdb_create_edge(i, i + 1, 'T', '{}')) FROM generate_series(1, 40) i;
        SELECT pdb_graph_store_build()});
    $node->backup('bkp');
    my $standby = PostgreSQL::Test::Cluster->new('standby');
    $standby->init_from_backup($node, 'bkp', has_streaming => 1);
    # The build is refused by the store, not cancelled for the replay.
    $standby->append_conf('postgresql.conf', 'max_standby_streaming_delay = -1');
    $standby->start;
    $node->wait_for_replay_catchup($standby);
    is($standby->safe_psql('postgres', $graph), '50|40', 'the standby has the graph');

    my $held = $standby->background_psql('postgres');
    $held->query_safe("SELECT pg_advisory_lock(x'5044425041555345'::bigint + $point{nodes_read})");
    my $builder = $standby->background_psql('postgres', on_error_stop => 0);
    my $bpid = $builder->query_safe('SELECT pg_backend_pid()');
    $builder->query_safe(q{SET plexaridb.debug_store_pause = 'nodes_read'});
    $builder->query_until(qr/started/, "\\echo started\nSELECT pdb_graph_store_build();\n\\echo ended\n");
    $standby->poll_query_until('postgres',
        "SELECT wait_event = 'advisory' FROM pg_stat_activity WHERE pid = $bpid")
      or die 'the build on the standby never reached its pause';

    $node->safe_psql('postgres', 'TRUNCATE pdb_nodes CASCADE');
    $node->wait_for_replay_catchup($standby);
    $held->quit;
    $builder->query_until(qr/ended/, '');
    like($builder->{stderr}, qr/the graph store was emptied while this build ran/,
        'a build on the standby gives up too');
    $builder->quit;
    is($standby->safe_psql('postgres', $graph), '0|0', 'the graph is empty there');
    $standby->promote;
    is($standby->safe_psql('postgres', $graph), '0|0', 'and after a promotion');
    $standby->stop;
}
$node->stop;
done_testing();
