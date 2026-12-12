# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 047_store_missing.pl — a database whose graph store is missing refuses.
#
# The graph's rows live only in the store's files.  A database that held a
# graph and has none of them (a copy of a template that held one, a store
# directory lost) must not read as an empty graph with no error.  The node
# counts, which live in heap tables and come along, tell it apart from a
# database that never held a graph:
#
#   1. a copy of a database that holds a graph refuses its first graph read;
#   2. a copy of a database with the extension and no graph reads empty and
#      takes writes;
#   3. a database whose graph tables were truncated reads empty and takes
#      writes, across a restart;
#   4. removing a database's store files refuses the next backend's read.
# (pg_upgrade without the store: 046_pg_upgrade_store.pl.)

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('storemissing');
$node->init;
$node->append_conf('postgresql.conf', qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
});
$node->start;

sub setup_db
{
    my ($db) = @_;
    $node->safe_psql('postgres', "CREATE DATABASE $db");
    $node->safe_psql($db, 'CREATE EXTENSION plexaridb');
    $node->safe_psql($db, "ALTER DATABASE $db SET search_path = plexaridb, public");
}

my $missing = qr/the graph store of database "[a-z_]+" is missing/;

# 1. a copy of a database that holds a graph
setup_db('withgraph');
$node->safe_psql('withgraph',
    q{SELECT count(*) FROM pdb_cypher('UNWIND range(1, 20) AS i CREATE (:SmPerson {n: i})')});
is($node->safe_psql('withgraph', 'SELECT count(*) FROM pdb_nodes'), '20', 'the source holds 20 nodes');
$node->safe_psql('postgres', 'CREATE DATABASE graphcopy TEMPLATE withgraph');
$node->safe_psql('postgres', 'ALTER DATABASE graphcopy SET search_path = plexaridb, public');
my ($rc, $out, $err) = $node->psql('graphcopy', 'SELECT count(*) FROM pdb_nodes');
like($err, $missing, 'a copy of a database with a graph refuses its graph read');
like($err, qr/HINT:.*pg_upgrade_plexaridb\.sh/s, 'and says what to do');
is($node->safe_psql('withgraph', 'SELECT count(*) FROM pdb_nodes'), '20', 'the source still reads');

# 2. a copy of a database with the extension and no graph
setup_db('nograph');
$node->safe_psql('postgres', 'CREATE DATABASE emptycopy TEMPLATE nograph');
$node->safe_psql('postgres', 'ALTER DATABASE emptycopy SET search_path = plexaridb, public');
is($node->safe_psql('emptycopy', 'SELECT count(*) FROM pdb_nodes'), '0',
   'a copy of a database with no graph reads empty');
$node->safe_psql('emptycopy',
    q{SELECT count(*) FROM pdb_cypher('CREATE (:SmPerson {n: 1})')});
is($node->safe_psql('emptycopy', 'SELECT count(*) FROM pdb_nodes'), '1', 'and takes a write');

# 3. a truncated graph
setup_db('truncated');
$node->safe_psql('truncated',
    q{SELECT count(*) FROM pdb_cypher('UNWIND range(1, 5) AS i CREATE (:SmPerson {n: i})')});
$node->safe_psql('truncated', 'SELECT pdb_graph_store_build()');
$node->safe_psql('truncated', 'TRUNCATE pdb_nodes CASCADE');
is($node->safe_psql('truncated', 'SELECT count(*) FROM pdb_nodes'), '0', 'a truncated graph reads empty');
$node->safe_psql('truncated',
    q{SELECT count(*) FROM pdb_cypher('CREATE (:SmPerson {n: 9})')});
$node->restart;
is($node->safe_psql('truncated', 'SELECT count(*) FROM pdb_nodes'), '1',
   'and takes a write that survives a restart');

# 4. a database's store files removed while it is down
setup_db('lost');
$node->safe_psql('lost',
    q{SELECT count(*) FROM pdb_cypher('UNWIND range(1, 3) AS i CREATE (:SmPerson {n: i})')});
my $oid = $node->safe_psql('postgres', "SELECT oid FROM pg_database WHERE datname = 'lost'");
$node->stop;
unlink glob($node->data_dir . "/pdb_csr/plexaridb_graph_store_${oid}_*");
$node->start;
($rc, $out, $err) = $node->psql('lost', 'SELECT count(*) FROM pdb_nodes');
like($err, $missing, 'a database whose store files were removed refuses');
is($node->safe_psql('nograph', 'SELECT count(*) FROM pdb_nodes'), '0',
   'beside it an empty database still reads');

$node->stop;
done_testing();
