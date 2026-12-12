# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 056_bulk_write_lock_table.pl -- bulk graph writes side by side fit the
# shared lock table at PostgreSQL's defaults.  A node's or an edge's lock is
# a stripe lock, one lock-table entry a stripe, kept to the transaction's
# end, and transactions in different databases never wait on each other's
# stripes, so each keeps its own set: as many entries as a family has
# stripes (plexaridb.h), at most.  On a cluster with the default
# max_locks_per_transaction and max_connections:
#  - eight databases, each with 5,000 nodes and 4,999 edges between them;
#  - eight sessions, one a database, each deletes its edges and then its
#    nodes through SQL and holds the transaction open, all at once: every
#    delete succeeds;
#  - each holds at most 256 stripes of either family;
# and the preloaded library warns at start when the lock table is too
# small for that many bulk writers, naming the setting.
# A regress test runs in one database and one session; the case is eight.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $sessions = 8;
my $nodes    = 5000;

my $node = PostgreSQL::Test::Cluster->new('bulk_write_lock_table');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor is off, so no build runs behind the test;
# 021_janitor_follows_store.pl tests the janitor.
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
# PostgreSQL's defaults, which the test library lowers.
$node->append_conf('postgresql.conf', "max_connections = 100");
$node->append_conf('postgresql.conf', "max_locks_per_transaction = 64");
$node->start;

$node->safe_psql('postgres', 'CREATE DATABASE w565_tmpl');
$node->safe_psql('w565_tmpl', 'CREATE EXTENSION plexaridb');
for my $i (1 .. $sessions)
{
    $node->safe_psql('postgres', "CREATE DATABASE w565_d$i TEMPLATE w565_tmpl");
    $node->safe_psql("w565_d$i", qq{
        ALTER DATABASE w565_d$i SET search_path = plexaridb, public;
        SET search_path = plexaridb, public;
        INSERT INTO pdb_nodes (node_id, node_type, node_labels)
        SELECT g, 'W565D', ARRAY['W565D'] FROM generate_series(1, $nodes) g;
        INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
        SELECT g, g, g + 1, 'W565R' FROM generate_series(1, $nodes - 1) g;
    });
}

# Every session deletes and keeps its transaction open, so all hold their
# locks together.
my @psql;
my $ok = 0;
my $stripes_max = 0;
for my $i (1 .. $sessions)
{
    my $s = $node->background_psql("w565_d$i", on_error_stop => 0);
    push @psql, $s;
    $s->query('BEGIN');
    my $edges = $s->query(q{
        WITH d AS (DELETE FROM pdb_edges WHERE edge_type = 'W565R' RETURNING 1)
        SELECT count(*) FROM d});
    my $gone = $s->query(q{
        WITH d AS (DELETE FROM pdb_nodes WHERE node_type = 'W565D' RETURNING 1)
        SELECT count(*) FROM d});
    if ($edges eq ($nodes - 1) && $gone eq "$nodes")
    {
        $ok++;
    }
    else
    {
        diag("session $i: $s->{stderr}");
    }
    $s->{stderr} = '';
    my $n = $s->query(q{
        SELECT max(c) FROM (SELECT count(DISTINCT objid) AS c FROM pg_locks
         WHERE locktype = 'advisory' AND objsubid IN (3, 4)
           AND pid = pg_backend_pid() GROUP BY objsubid) f});
    $stripes_max = $n if $n =~ /^\d+$/ && $n > $stripes_max;
}
is($ok, $sessions, "all $sessions bulk deletes succeed side by side");
cmp_ok($stripes_max, '<=', 256, 'each holds at most 256 stripes a family');

for my $s (@psql)
{
    $s->query('ROLLBACK');
    $s->quit;
}
is($node->safe_psql('w565_d1', q{SELECT count(*) FROM pdb_nodes WHERE node_type = 'W565D'}),
    "$nodes", 'rolled back: the nodes are there');

# The defaults hold eight bulk writers: no warning at start.  Fewer
# connections make the table too small for them, and the start says so.
ok(!$node->log_contains('fewer than \d+ concurrent bulk graph writers'),
    'no lock-table warning at the default settings');
$node->append_conf('postgresql.conf', "max_connections = 20");
my $offset = -s $node->logfile;
$node->restart;
ok($node->log_contains('fewer than \d+ concurrent bulk graph writers', $offset)
        && $node->log_contains('Raise max_locks_per_transaction to at least', $offset),
    'a lock table too small for the bulk writers is warned of at start, naming the setting');

$node->stop;
done_testing();
