# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A MERGE under REPEATABLE READ refuses, with a serialization failure, when
# a creator of its pattern may have committed where its snapshot cannot see
# it.  The engine remembers recent creators in shared memory, which a
# restart clears; a transaction prepared before the restart may still commit
# a creation the cleared table never saw.  Only such a transaction calls for
# caution after a restart:
#   1. a lone MERGE after a restart creates its rows;
#   2. so does one while a transaction that began before the first MERGE is
#      open in another database;
#   3. a MERGE whose snapshot predates the commit of a transaction prepared
#      before the restart, which created the same pattern, is refused, and
#      the pattern exists once afterwards;
#   4. the same when the prepared transaction created its pattern inside a
#      savepoint;
#   5. a transaction that began before the first MERGE after the restart,
#      was listed as in progress by a snapshot and has committed since cannot
#      be told from a prepared one by its xid: that MERGE is refused once,
#      and its retry creates the row.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('merge_restart');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "max_prepared_transactions = 4");
$node->start;

foreach my $db ('merge_a', 'merge_b')
{
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->safe_psql($db, 'CREATE EXTENSION plexaridb');
    $node->safe_psql('postgres', "ALTER DATABASE $db SET search_path = plexaridb, public");
}

my $path_merge = "SELECT count(*) FROM pdb_cypher("
  . "'UNWIND [1, 1] AS i MERGE (:RestartA {k: i})-[:R]->(:RestartB {k: i}) RETURN i')";

# 1. Nothing else runs.
$node->restart;
is($node->safe_psql('merge_a', "BEGIN ISOLATION LEVEL REPEATABLE READ; $path_merge; COMMIT;"),
   '2', 'a lone MERGE under REPEATABLE READ after a restart is not refused');

# 2. A transaction in another database holds an xid from before the first
# MERGE after the restart, and stays open.
$node->restart;
my $other = $node->background_psql('merge_b');
$other->query_safe('BEGIN');
$other->query_safe('SELECT txid_current() IS NOT NULL');
is($node->safe_psql('merge_a',
        "BEGIN ISOLATION LEVEL REPEATABLE READ; "
      . "SELECT count(*) FROM pdb_cypher('MERGE (x:RestartC {k: 1}) RETURN x'); COMMIT;"),
   '1', "another database's open transaction does not refuse a MERGE after a restart");
$other->query_safe('ROLLBACK');
$other->quit;

# 3. A transaction that created a pattern is prepared, and the server
# restarts.  A snapshot taken before it commits does not see its node.
$node->safe_psql('merge_a',
    "BEGIN; SELECT count(*) FROM pdb_cypher('MERGE (x:RestartP {k: 1}) RETURN x'); "
  . "PREPARE TRANSACTION 'merge_restart_p';");
$node->restart;
my $reader = $node->background_psql('merge_a', on_error_stop => 0);
$reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$reader->query_safe('SELECT count(*) FROM pdb_nodes');
$node->safe_psql('merge_a', "COMMIT PREPARED 'merge_restart_p'");
$reader->{stderr} = '';
$reader->query("SELECT count(*) FROM pdb_cypher('MERGE (x:RestartP {k: 1}) RETURN x')");
like($reader->{stderr}, qr/could not serialize access due to a concurrent MERGE/,
    'a MERGE that cannot see a creator prepared before the restart is refused');
$reader->{stderr} = '';
$reader->query('ROLLBACK');
$reader->quit;

is($node->safe_psql('merge_a',
        "BEGIN ISOLATION LEVEL REPEATABLE READ; "
      . "SELECT count(*) FROM pdb_cypher('MERGE (x:RestartP {k: 1}) RETURN x'); COMMIT; "
      . "SELECT count(*) FROM pdb_nodes WHERE node_type = 'RestartP';"),
   "1\n1", 'the pattern exists once, and a later MERGE matches it');

# 4. The creator worked inside a savepoint; what is prepared and committed
# is its top-level transaction.
$node->safe_psql('merge_a',
    "BEGIN; SAVEPOINT s; SELECT count(*) FROM pdb_cypher('MERGE (x:RestartS {k: 1}) RETURN x'); "
  . "RELEASE SAVEPOINT s; PREPARE TRANSACTION 'merge_restart_s';");
$node->restart;
$reader = $node->background_psql('merge_a', on_error_stop => 0);
$reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$reader->query_safe('SELECT count(*) FROM pdb_nodes');
$node->safe_psql('merge_a', "COMMIT PREPARED 'merge_restart_s'");
$reader->{stderr} = '';
$reader->query("SELECT count(*) FROM pdb_cypher('MERGE (x:RestartS {k: 1}) RETURN x')");
like($reader->{stderr}, qr/could not serialize access due to a concurrent MERGE/,
    'a creator prepared before the restart inside a savepoint is not missed');
$reader->{stderr} = '';
$reader->query('ROLLBACK');
$reader->quit;
is($node->safe_psql('merge_a', "SELECT count(*) FROM pdb_nodes WHERE node_type = 'RestartS'"),
   '1', 'its pattern exists once');

# 5. An ordinary transaction in another database, older than the first MERGE
# after the restart, open at the snapshot and committed before the MERGE.
$node->restart;
$other = $node->background_psql('merge_b');
$other->query_safe('BEGIN');
$other->query_safe('SELECT txid_current() IS NOT NULL');
# A later transaction ends first, so the snapshot lists the open one as in
# progress; one above everything that had ended is not listed, and is known
# to have begun after the restart.
$node->safe_psql('merge_b', 'SELECT txid_current()');
$reader = $node->background_psql('merge_a', on_error_stop => 0);
$reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
$reader->query_safe('SELECT count(*) FROM pdb_nodes');
$other->query_safe('COMMIT');
$other->quit;
$reader->{stderr} = '';
$reader->query("SELECT count(*) FROM pdb_cypher('MERGE (x:RestartU {k: 1}) RETURN x')");
like($reader->{stderr}, qr/could not serialize access due to a concurrent MERGE/,
    'a transaction from before the first MERGE that committed after the snapshot refuses once');
$reader->{stderr} = '';
$reader->query('ROLLBACK');
$reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
is($reader->query_safe("SELECT count(*) FROM pdb_cypher('MERGE (x:RestartU {k: 1}) RETURN x')"),
   '1', 'and the retry creates the row');
$reader->query_safe('COMMIT');
$reader->quit;

$node->stop;
done_testing();
