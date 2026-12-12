# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# 046_pg_upgrade_store.pl — pg_upgrade of a cluster that holds a graph.
#
# The graph's rows live in the store's files under the data directory
# (pdb_csr/), not in the tables' relation files, so pg_upgrade alone does
# not carry them.  The old cluster holds nodes, relationships, properties
# and a uniqueness constraint, a built base and changes made since it.  It
# is upgraded by pg_upgrade_plexaridb.sh as installed beside pg_upgrade (the
# documented procedure; scripts/pg_upgrade_plexaridb.sh),
# in copy mode and in link mode; the new cluster must answer as the old one
# did, keep the constraint, and write, restart and rebuild.  One upgrade by
# pg_upgrade alone shows what the script adds: without it the new cluster
# refuses to read the graph.
#
# PDB_UPGRADE_OLD and PDB_UPGRADE_NEW name the two installations (e.g.
# /usr/lib/postgresql/16); both default to the one on PATH.
# scripts/ci/upgrade-matrix.sh runs it across major versions.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $old_path = $ENV{PDB_UPGRADE_OLD};
my $new_path = $ENV{PDB_UPGRADE_NEW};
my %old_opt = $old_path ? (install_path => $old_path) : ();
my %new_opt = $new_path ? (install_path => $new_path) : ();

my $conf = qq{
shared_preload_libraries = 'plexaridb'
plexaridb.csr_wal_enabled = on
plexaridb.csr_janitor_enabled = off
};

my $probe = q{
SELECT (SELECT count(*) FROM pdb_nodes WHERE node_type = 'UpPerson')
    || ' ' || (SELECT count(*) FROM pdb_edges WHERE edge_type = 'KNOWS')
    || ' ' || (SELECT count(*) FROM pdb_cypher('MATCH (p:UpPerson {n: 1007}) RETURN p'))
    || ' ' || (SELECT count(*) FROM pdb_cypher(
                 'MATCH (:UpPerson {n: 1})-[:KNOWS*1..5]->(q) RETURN DISTINCT q'))
    || ' ' || COALESCE((SELECT sum((properties->>'w')::int) FROM pdb_edges
                         WHERE edge_type = 'KNOWS'), 0)
};

# An old cluster holding the graph: 200 people, a ring of KNOWS, a
# uniqueness constraint; a build; then changes since it (a node, a
# relationship, a property change, a delete), held only in the journal.
sub old_cluster
{
    my ($name) = @_;
    my $old = PostgreSQL::Test::Cluster->new($name, %old_opt);
    # checksums on both sides: PostgreSQL 18's initdb turns them on by
    # default, and pg_upgrade needs the two clusters to agree
    $old->init(extra => ['--data-checksums']);
    $old->append_conf('postgresql.conf', $conf);
    $old->start;
    $old->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
    $old->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
    $old->safe_psql('postgres', q{
SELECT pdb_cypher('CREATE CONSTRAINT FOR (p:UpPerson) REQUIRE p.email IS UNIQUE');
SELECT count(*) FROM pdb_cypher('UNWIND range(1, 200) AS i
    CREATE (:UpPerson {email: ''p'' + i + ''@x'', n: i})');
SELECT count(*) FROM pdb_cypher('MATCH (a:UpPerson), (b:UpPerson) WHERE b.n = a.n % 200 + 1
    CREATE (a)-[:KNOWS {w: a.n}]->(b)');
SELECT pdb_graph_store_build();
SELECT count(*) FROM pdb_cypher('CREATE (:UpPerson {email: ''new@x'', n: 201})');
SELECT count(*) FROM pdb_cypher('MATCH (a:UpPerson {n: 200}), (b:UpPerson {n: 201}) CREATE (a)-[:KNOWS {w: 0}]->(b)');
SELECT count(*) FROM pdb_cypher('MATCH (p:UpPerson {n: 7}) SET p.n = 1007');
SELECT count(*) FROM pdb_cypher('MATCH (p:UpPerson {n: 9}) DETACH DELETE p');
});
    # 200 + 1 - 1 people; 200 + 1 - 2 relationships; their weights
    is($old->safe_psql('postgres', $probe), '200 199 1 5 20083', "$name: the old cluster answers");
    $old->stop;
    return $old;
}

sub new_cluster
{
    my ($name) = @_;
    my $new = PostgreSQL::Test::Cluster->new($name, %new_opt);
    $new->init(extra => ['--data-checksums']);
    $new->append_conf('postgresql.conf', $conf);
    return $new;
}

sub upgrade_args
{
    my ($old, $new, @mode) = @_;
    return ('-d', $old->data_dir, '-D', $new->data_dir,
            '-b', $old->config_data('--bindir'), '-B', $new->config_data('--bindir'),
            '-s', $new->host, '-p', $old->port, '-P', $new->port, '--no-sync', @mode);
}

my $workdir = PostgreSQL::Test::Utils::tempdir;
chdir $workdir;

# pg_upgrade alone: the tables come across, the graph does not, and the
# new cluster refuses to read it rather than answer empty.
{
    my $old = old_cluster('bare_old');
    my $new = new_cluster('bare_new');
    command_ok([ $new->config_data('--bindir') . '/pg_upgrade', upgrade_args($old, $new) ],
               'pg_upgrade alone runs');
    $new->start;
    my ($rc, $out, $err) = $new->psql('postgres', 'SELECT count(*) FROM pdb_nodes');
    like($err, qr/the graph store of database "postgres" is missing/,
         'pg_upgrade alone: the graph read refuses, naming the missing store');
    $new->stop;
}

# The documented procedure, in each transfer mode.
for my $mode ('--copy', '--link')
{
    my $old = old_cluster("old$mode");
    my $new = new_cluster("new$mode");
    command_ok([ $new->config_data('--bindir') . '/pg_upgrade_plexaridb.sh',
                 upgrade_args($old, $new, $mode) ],
               "$mode: pg_upgrade_plexaridb.sh runs");
    $new->start;
    is($new->safe_psql('postgres', $probe), '200 199 1 5 20083',
       "$mode: the upgraded cluster answers as the old one did");

    my ($rc, $out, $err) = $new->psql('postgres',
        q{SELECT count(*) FROM pdb_cypher('CREATE (:UpPerson {email: ''p1@x'', n: 999})')});
    like($err, qr/already exists|violates|unique/i,
         "$mode: the uniqueness constraint refuses a taken email");

    $new->safe_psql('postgres', q{
SELECT count(*) FROM pdb_cypher('CREATE (:UpPerson {email: ''after@x'', n: 300})');
SELECT count(*) FROM pdb_cypher('MATCH (a:UpPerson {n: 300}), (b:UpPerson {n: 1}) CREATE (a)-[:KNOWS {w: 5}]->(b)');
});
    $new->restart;
    is($new->safe_psql('postgres', $probe), '201 200 1 5 20088',
       "$mode: a write after the upgrade survives a restart");
    $new->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
    $new->restart;
    is($new->safe_psql('postgres', $probe), '201 200 1 5 20088',
       "$mode: and a build of the store");
    $new->stop;
}

done_testing();
