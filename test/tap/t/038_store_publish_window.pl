# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A reader's base and the changes it lays over that base come from one
# publish.
#
# A store reader maps a base and reads the changes since it: from the
# shared buffer when the buffer extends that base, from the journal when a
# newer base has replaced it (a transaction holds the base it began with
# until it ends).  A build publishes in steps: it renames its base into
# place, then, under the slot lock, empties the buffer of what it folded
# and moves the build time.  A reader that judged its base current outside
# that lock, or stamped the base it had opened with the time of a later
# publish, would lay the emptied buffer over its old base and lose every
# row the build folded: a statement creating a chain of relationships
# across a build would find its own nodes missing.
#
# plexaridb.debug_store_pause holds one session at one point of the
# window, so each read below lands inside it.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More tests => 16;

my $node = PostgreSQL::Test::Cluster->new('publish_window');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# No janitor: the builds below are the test's own.
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

$node->safe_psql('postgres', 'CREATE DATABASE pw');
$node->safe_psql('pw', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE pw SET search_path = plexaridb, public, pg_catalog');

my $pause_key = sub { my ($n) = @_; return "x'5044425041555345'::bigint + $n"; };

# Nodes lo..hi, committed and pending: the next build folds them.
my $fill = sub {
    my ($lo, $hi) = @_;
    $node->safe_psql('pw', qq{
        SELECT count(pdb_create_node(i, 'pw', '{}'::jsonb)) FROM generate_series($lo, $hi) i});
};

my $wait_for = sub {
    my ($pid, $cond, $what) = @_;
    $node->poll_query_until('postgres', qq{
        SELECT $cond FROM pg_stat_activity WHERE pid = $pid})
      or die "$what never happened";
};

# The consume window.  A transaction reads once (and holds the base it
# mapped); a build folds the pending nodes and stops under the slot lock
# with the buffer emptied and the build time not yet moved; the
# transaction's next statement runs then.
my $across_consume = sub {
    my ($isolation, $sql) = @_;
    my $a = $node->background_psql('pw', on_error_stop => 0);
    $a->query_safe("BEGIN ISOLATION LEVEL $isolation");
    $a->query_safe('SELECT count(*) FROM pdb_nodes');
    my $b = $node->background_psql('pw');
    my $bpid = $b->query_safe('SELECT pg_backend_pid()');
    $b->query_safe(q{SET plexaridb.debug_store_pause = 'consume'});
    $b->query_until(qr/building/, "\\echo building\nSELECT pdb_graph_store_build();\n");
    $wait_for->($bpid, q{wait_event = 'PgSleep'}, 'the build pausing at the consume');
    $a->{stderr} = '';
    my $out = $a->query($sql);
    my $err = $a->{stderr};
    $a->query_safe('COMMIT');
    $a->quit;
    $b->query('SELECT 1');
    $b->quit;
    return ($out, $err);
};

my $log_at = -s $node->logfile;
my $consumes = sub {
    my $log = slurp_file($node->logfile, $log_at);
    my $n = () = $log =~ /debug_store_pause: a reader queued at consume/g;
    return $n;
};

$fill->(1, 300);
my ($out, $err) = $across_consume->('READ COMMITTED',
    'SELECT count(*) FROM pdb_nodes WHERE node_id IN (186, 187)');
is("$out|$err", '2|', 'a read by id across the consume finds both nodes');

$fill->(2001, 2300);
($out, $err) = $across_consume->('READ COMMITTED', q{
    SELECT count(*) FROM pdb_cypher('MATCH (a:pw), (b:pw) WHERE id(a) = 2186 AND id(b) = 2187
                                     MERGE (a)-[:chain]->(b) RETURN 1')});
is("$out|$err", '1|', 'a Cypher MERGE across the consume finds both ends');

$fill->(3001, 3300);
($out, $err) = $across_consume->('REPEATABLE READ',
    'SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 3001 AND 3300');
is("$out|$err", '300|', 'a REPEATABLE READ count across the consume counts every node');

is($consumes->(), 3, 'each of those reads queued on the build\'s lock inside the window');

# The map window.  A new session opens the base and stops before it reads
# anything of it; a build publishes and finishes; the session goes on with
# the base it opened, which the build has replaced.
my $across_map = sub {
    my ($sql) = @_;
    my $t = $node->background_psql('pw');
    $t->query_safe("SELECT pg_advisory_lock(" . $pause_key->(3) . ")");
    my $a = $node->background_psql('pw', on_error_stop => 0);
    my $apid = $a->query_safe('SELECT pg_backend_pid()');
    $a->query_safe(q{SET plexaridb.debug_store_pause = 'map'});
    $a->query_until(qr/reading/, "\\echo reading\n$sql;\n");
    $wait_for->($apid, q{wait_event = 'advisory'}, 'the reader pausing at the map');
    $node->safe_psql('pw', 'SELECT pdb_graph_store_build()');
    $t->query_safe("SELECT pg_advisory_unlock(" . $pause_key->(3) . ")");
    $t->quit;
    $a->{stderr} = '';
    my $out = $a->query_until(qr/done\n/, "\\echo done\n");
    $out =~ s/\n?done\n//;
    my $err = $a->{stderr};
    $a->quit;
    return ($out, $err);
};

$fill->(4001, 4300);
($out, $err) = $across_map->('SELECT count(*) FROM pdb_nodes WHERE node_id IN (4186, 4187)');
is("$out|$err", '2|', 'a session that opened the base before a publish finds both nodes');

$fill->(5001, 5300);
($out, $err) = $across_map->(q{SELECT count(*) FROM (SELECT pdb_create_edge(5186, 5187, 'chain')) e});
is("$out|$err", '1|', 'and creates a relationship between them');

# The publish window.  A build has renamed its base into place and not yet
# consumed the buffer; a new session maps the new base then.  Its buffer
# still holds what the base folded, which must not count twice.
my $across_publish = sub {
    my ($sql) = @_;
    my $t = $node->background_psql('pw');
    $t->query_safe("SELECT pg_advisory_lock(" . $pause_key->(1) . ")");
    my $b = $node->background_psql('pw');
    my $bpid = $b->query_safe('SELECT pg_backend_pid()');
    $b->query_safe(q{SET plexaridb.debug_store_pause = 'publish'});
    $b->query_until(qr/building/, "\\echo building\nSELECT pdb_graph_store_build();\n");
    $wait_for->($bpid, q{wait_event = 'advisory'}, 'the build pausing at the publish');
    my $a = $node->background_psql('pw', on_error_stop => 0);
    $a->{stderr} = '';
    my $out = $a->query($sql);
    my $err = $a->{stderr};
    $a->quit;
    my $still = $node->safe_psql('postgres',
        "SELECT wait_event FROM pg_stat_activity WHERE pid = $bpid");
    $t->query_safe("SELECT pg_advisory_unlock(" . $pause_key->(1) . ")");
    $t->quit;
    $b->query('SELECT 1');
    $b->quit;
    return ($out, $err, $still);
};

$fill->(6001, 6300);
$node->safe_psql('pw', q{
    SELECT count(pdb_create_edge(i, i + 1, 'chain')) FROM generate_series(6001, 6299) i});
my $still;
($out, $err, $still) = $across_publish->(
    'SELECT count(*) FROM pdb_nodes WHERE node_id BETWEEN 6001 AND 6300');
is("$out|$err", '300|', 'a session that maps the new base before the consume counts each node once');
is($still, 'advisory', 'while the build still waited between its rename and its consume');

$fill->(7001, 7300);
$node->safe_psql('pw', q{
    SELECT count(pdb_create_edge(i, i + 1, 'chain')) FROM generate_series(7001, 7299) i});
($out, $err) = $across_publish->(q{
    SELECT count(*) FROM pdb_edges_topology WHERE from_node BETWEEN 7001 AND 7300});
is("$out|$err", '299|', 'and each relationship once');

$fill->(8001, 8300);
$node->safe_psql('pw', q{
    SELECT count(pdb_create_edge(i, i + 1, 'chain')) FROM generate_series(8001, 8299) i});
($out, $err) = $across_publish->(q{
    SELECT count(*) FROM pdb_cypher('MATCH (a:pw)-[:chain]->(b:pw) WHERE id(a) = 8186 RETURN b')});
is("$out|$err", '1|', 'and a Cypher hop finds one neighbour');

# Settled: every node and relationship once, after a last build.
$node->safe_psql('pw', 'SELECT pdb_graph_store_build()');
is($node->safe_psql('pw', 'SELECT count(*) FROM pdb_nodes'), '2400',
   'every node once after the builds');
is($node->safe_psql('pw', 'SELECT count(*) FROM pdb_edges_topology'), '899',
   'every relationship once after the builds');
is($node->safe_psql('pw', q{SELECT count(*) FROM pdb_nodes WHERE node_id IN (186, 187, 2186, 2187, 4186, 4187)}),
   '6', 'the nodes read across the windows are there');

# The truncate window.  A TRUNCATE stops after it rolled the journal and
# before it removes anything; a session that takes no lock on the store's
# tables (the label probe) reads then.  The TRUNCATE has not committed: the
# session sees every node, those in the base and those only in the delta.
# (The base, the buffer and the build time change together: were the time
# and the buffer to change first, a backend that mapped then would take
# the old base alone as current.)
$node->safe_psql('pw', 'SELECT pdb_graph_store_build()');
$node->safe_psql('pw', q{
    SELECT count(pdb_create_node(i, 'pw', '{}'::jsonb)) FROM generate_series(9001, 9300) i});
{
    my $t = $node->background_psql('pw');
    $t->query_safe("SELECT pg_advisory_lock(" . $pause_key->(4) . ")");
    my $x = $node->background_psql('pw', on_error_stop => 0);
    my $xpid = $x->query_safe('SELECT pg_backend_pid()');
    $x->query_safe(q{SET plexaridb.debug_store_pause = 'truncate'});
    $x->query_until(qr/truncating/, "\\echo truncating\nTRUNCATE pdb_nodes;\n");
    $wait_for->($xpid, q{wait_event = 'advisory'}, 'the TRUNCATE pausing before it removes the base');
    my $during = $node->safe_psql('pw', q{
        SELECT pdb_node_has_label(186, 'pw')::text || '/' || pdb_node_has_label(9186, 'pw')::text});
    $t->query_safe("SELECT pg_advisory_unlock(" . $pause_key->(4) . ")");
    $t->quit;
    $x->{stderr} = '';
    $x->query_until(qr/done\n/, "\\echo done\n");
    my $terr = $x->{stderr};
    $x->quit;
    is($during, 'true/true',
       'a reader during an uncommitted TRUNCATE sees the nodes of the base and of the delta');
    unlike($terr, qr/ERROR/, 'the TRUNCATE commits');
    is($node->safe_psql('pw', q{
           SELECT count(*)::text || '/' || pdb_node_has_label(9186, 'pw')::text FROM pdb_nodes}),
       '0/false', 'and after it, nothing');
}

$node->stop;
