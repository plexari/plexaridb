# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use JSON::PP;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# ============================================================================
# The graph across a pgBackRest backup and restore.
#
# The graph store is a directory of files under the data directory
# (pdb_csr), beside the tables PostgreSQL knows.  A physical backup has to
# carry those files, and recovery has to bring them to the same point as the
# tables by replaying the store's WAL records.  pg_basebackup copies the
# whole directory every time.  pgBackRest also takes incremental backups,
# which copy only the files whose size or modification time changed since
# the backup before, and restores in place by comparing what is on disk with
# the backup (--delta).
#
# This test takes a full backup, changes the graph and rebuilds the store,
# takes an incremental backup, and changes the graph again.  It then
# restores twice in place:
#
#   1. the incremental backup, replaying archived WAL up to a named restore
#      point set after the last change that must be kept;
#   2. the full backup alone, to the point where it became consistent.
#
# After each restore the graph must answer as it did at that point, through
# the tables and through Cypher reads that go to the store.
#
# The test is skipped where pgBackRest is not installed.
# ============================================================================

my $found = 0;
for my $dir (split /:/, $ENV{PATH} // '')
{
	$found = 1 if -x "$dir/pgbackrest";
}
plan skip_all => 'pgbackrest is not installed' unless $found;

my $work = tempdir(CLEANUP => 1);
make_path("$work/repo", "$work/log", "$work/lock", "$work/spool");

my $node = PostgreSQL::Test::Cluster->new('pgbackrest');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
wal_level = replica
archive_mode = on
archive_command = 'pgbackrest --stanza=tap archive-push %p'
});
# The janitor is off: this test builds the store itself, and a build of the
# janitor's beside one of its own would make that one skip with a NOTICE
# (scripts/check-tap-janitor.sh asks for this line).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");

# pgBackRest reads its settings from the file this variable names.  The
# server inherits the variable, so the archive and restore commands it runs
# find the same repository as the commands below.
my $conf = "$work/pgbackrest.conf";
open(my $fh, '>', $conf) or die "cannot write $conf: $!";
print $fh "[global]\n",
  "repo1-path=$work/repo\n",
  "log-path=$work/log\n",
  "lock-path=$work/lock\n",
  "spool-path=$work/spool\n",
  "log-level-console=warn\n",
  "log-level-file=off\n",
  "start-fast=y\n",
  "[tap]\n",
  "pg1-path=" . $node->data_dir . "\n",
  "pg1-port=" . $node->port . "\n",
  "pg1-socket-path=" . $node->host . "\n";
close($fh);
$ENV{PGBACKREST_CONFIG} = $conf;

$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
$node->command_ok([ 'pgbackrest', '--stanza=tap', 'stanza-create' ], 'the stanza is created');

# Nodes lo..hi of a chain, each linked to the node before it.
sub grow
{
	my ($lo, $hi) = @_;
	$node->safe_psql('postgres', qq{
		SELECT count(*) FROM pdb_cypher('UNWIND range($lo, $hi) AS i CREATE (:TapBk {k: i})');
		SELECT count(*) FROM pdb_cypher('MATCH (a:TapBk), (b:TapBk) WHERE b.k >= $lo AND b.k <= $hi AND a.k = b.k - 1 CREATE (a)-[:TAPBK_NEXT]->(b)');
	});
}

# What the graph answers: the rows of the node and relationship tables, then
# three Cypher reads -- one hop, two hops, and a property written by SET.
my $answers = q{
	SELECT (SELECT count(*) FROM pdb_nodes WHERE node_labels @> ARRAY['TapBk'])
	    || ' ' || (SELECT count(*) FROM pdb_edges WHERE edge_type = 'TAPBK_NEXT')
	    || ' ' || (SELECT string_agg(r::text, ',') FROM pdb_cypher(
	           'MATCH (a:TapBk)-[:TAPBK_NEXT]->(b:TapBk) RETURN count(*) AS c, sum(a.k) AS sa, sum(b.k) AS sb') r)
	    || ' ' || (SELECT string_agg(r::text, ',') FROM pdb_cypher(
	           'MATCH (a:TapBk)-[:TAPBK_NEXT]->()-[:TAPBK_NEXT]->(c:TapBk) RETURN count(*) AS c, sum(c.k) AS sc') r)
	    || ' ' || (SELECT string_agg(r::text, ',') FROM pdb_cypher(
	           'MATCH (n:TapBk) WHERE n.tag = ''kept'' RETURN count(*) AS c, sum(n.k) AS s') r)};

# ----------------------------------------------------------------------------
# The full backup: a built store, and changes in its journal after the build.
# ----------------------------------------------------------------------------
grow(1, 200);
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
grow(201, 220);
my $at_full = $node->safe_psql('postgres', $answers);
$node->command_ok([ 'pgbackrest', '--stanza=tap', '--type=full', 'backup' ], 'a full backup');

# ----------------------------------------------------------------------------
# The incremental backup: nodes deleted, properties set, the chain grown, the
# store rebuilt -- which replaces the files the full backup copied -- and
# more changes in the new journal.
# ----------------------------------------------------------------------------
$node->safe_psql('postgres', q{
	SELECT count(*) FROM pdb_cypher('MATCH (n:TapBk) WHERE n.k <= 10 DETACH DELETE n');
	SELECT count(*) FROM pdb_cypher('MATCH (n:TapBk) WHERE n.k % 7 = 0 SET n.tag = ''kept''');
});
grow(221, 400);
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
grow(401, 420);
my $at_incr = $node->safe_psql('postgres', $answers);
isnt($at_incr, $at_full, 'the graph changed between the two backups');
$node->command_ok([ 'pgbackrest', '--stanza=tap', '--type=incr', 'backup' ], 'an incremental backup');

# ----------------------------------------------------------------------------
# After the last backup, in archived WAL alone: more changes, another build,
# changes after it, the restore point, and changes that must not come back.
# ----------------------------------------------------------------------------
grow(421, 440);
$node->safe_psql('postgres', q{
	SELECT count(*) FROM pdb_cypher('MATCH (n:TapBk) WHERE n.k > 400 AND n.k % 2 = 0 SET n.tag = ''kept''');
	SELECT pdb_graph_store_build();
});
grow(441, 450);
my $at_point = $node->safe_psql('postgres', $answers);
isnt($at_point, $at_incr, 'the graph changed after the incremental backup');
$node->safe_psql('postgres', q{SELECT pg_create_restore_point('tap_point')});
grow(451, 470);
isnt($node->safe_psql('postgres', $answers), $at_point, 'the graph changed after the restore point');

# The segment holding the last change reaches the repository.
my $segment = $node->safe_psql('postgres', 'SELECT pg_walfile_name(pg_current_wal_lsn())');
$node->safe_psql('postgres', 'SELECT pg_switch_wal()');
$node->poll_query_until('postgres',
	"SELECT last_archived_wal >= '$segment' FROM pg_stat_archiver")
  or die 'the last WAL segment was not archived';

my $info = decode_json(
	(run_command([ 'pgbackrest', '--stanza=tap', '--output=json', 'info' ]))[0]);
my @backups = @{ $info->[0]{backup} };
is(scalar(@backups), 2, 'the repository holds the two backups');
is($backups[1]{type}, 'incr', 'the second is incremental');
my $full_label = $backups[0]{label};

$node->stop;

# A restored server archives nothing: its WAL would join the repository the
# next restore reads.
sub start_restored
{
	$node->append_conf('postgresql.auto.conf', "archive_mode = off");
	$node->start;
}

# ----------------------------------------------------------------------------
# 1. The incremental backup and the WAL after it, up to the restore point.
# ----------------------------------------------------------------------------
$node->command_ok(
	[
		'pgbackrest', '--stanza=tap', '--delta', '--type=name',
		'--target=tap_point', '--target-action=promote', 'restore'
	],
	'restore to the restore point, in place');
start_restored();
$node->poll_query_until('postgres', 'SELECT NOT pg_is_in_recovery()')
  or die 'the restored server did not leave recovery';
is($node->safe_psql('postgres', $answers), $at_point,
	'at the restore point the graph answers as it did then');
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($node->safe_psql('postgres', $answers), $at_point,
	'and a store built from the restored tables answers the same');
$node->stop;

# ----------------------------------------------------------------------------
# 2. The full backup alone.
# ----------------------------------------------------------------------------
$node->command_ok(
	[
		'pgbackrest', '--stanza=tap', '--delta', "--set=$full_label",
		'--type=immediate', '--target-action=promote', 'restore'
	],
	'restore the full backup, in place');
start_restored();
$node->poll_query_until('postgres', 'SELECT NOT pg_is_in_recovery()')
  or die 'the restored server did not leave recovery';
is($node->safe_psql('postgres', $answers), $at_full,
	'at the full backup the graph answers as it did then');
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($node->safe_psql('postgres', $answers), $at_full,
	'and a store built from the restored tables answers the same');
$node->stop;

done_testing();
