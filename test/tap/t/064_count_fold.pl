# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# When the count store's deltas are folded into its base.
#
# Every node write adds rows to the count deltas (pdb_label_count_deltas,
# and for relationships pdb_edge_type_count_deltas and
# pdb_triple_count_deltas), and a reader adds them to the base.  A READ
# COMMITTED commit that leaves 4096 or more rows pending folds them, if
# the fold's lock is free.  A commit that finds the lock held skips its
# fold and goes on, and its rows wait for the next fold: the lock's
# holder read the deltas before that commit and does not fold them.  A
# REPEATABLE READ commit never folds.  The counts are right whichever
# way it goes, since a reader adds the deltas to the base; only how many
# rows a reader adds up changes.
#
# The janitor also folds, on its own schedule, so the timing is only
# exact with it off: this cluster runs with plexaridb.csr_janitor_enabled
# off, and the test checks that no janitor runs before relying on it.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('count_fold');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

$node->safe_psql('postgres', 'CREATE DATABASE cf');
$node->safe_psql('cf', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE cf SET search_path = plexaridb, public, pg_catalog');

is($node->safe_psql('cf', q{
       SELECT current_setting('plexaridb.csr_janitor_enabled') || '/' ||
              (SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'pdb_csr_janitor')}),
   'off/0', 'the janitor is off and no janitor runs: only this test folds');

my $deltas = sub {
    return $node->safe_psql('cf', 'SELECT count(*) FROM pdb_label_count_deltas');
};
my $counted = sub {
    my ($like) = @_;
    return $node->safe_psql('cf', qq{
        SELECT coalesce(sum(count), 0) FROM pdb_label_counts WHERE label LIKE '$like'});
};
my $insert_wide = sub {
    my ($from, $prefix) = @_;
    return qq{INSERT INTO pdb_nodes (node_id, node_type, node_labels)
              SELECT $from + g, 'CF', ARRAY['$prefix' || g] FROM generate_series(1, 4100) g};
};

# A READ COMMITTED commit with 4100 rows pending folds them.
$node->safe_psql('cf', $insert_wide->(100000, 'CFa'));
is($deltas->(), '0', 'a commit leaving 4100 deltas folds them at its commit');
is($node->safe_psql('cf', q{SELECT count(*) FROM pdb_label_count_base WHERE label LIKE 'CFa%'}),
   '4100', 'into the base, one row a label');

# A REPEATABLE READ commit never folds.
$node->safe_psql('cf', qq{
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    DELETE FROM pdb_nodes WHERE node_id BETWEEN 100001 AND 104100;
    COMMIT});
is($deltas->(), '4100', 'a REPEATABLE READ commit leaves its deltas');
is($counted->('CFa%'), '0', 'and the counts are right: base plus deltas');

# A tenant writer, without EXECUTE on the fold, folds at its commit: the
# count triggers fold as the table's owner.
$node->safe_psql('cf', q{
    CREATE ROLE cf_writer;
    SELECT pdb_grant_tenant_access('cf_writer') IS NOT NULL});
is($node->safe_psql('cf',
       q{SELECT has_function_privilege('cf_writer', 'pdb_count_store_compact()', 'EXECUTE')}),
   'f', 'the tenant writer may not call the fold');
$node->safe_psql('cf', q{
    SET ROLE cf_writer;
    INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (110000, 'CF', ARRAY['CFt'])});
is($deltas->(), '0', 'its commit, past the threshold, folds every pending row');
$node->safe_psql('cf', q{
    DELETE FROM pdb_nodes WHERE node_id = 110000;
    SELECT pdb_count_store_compact();
    DROP OWNED BY cf_writer;
    DROP ROLE cf_writer});

# A commit that finds the fold's lock held skips its fold.  Another session
# holds the lock in an open fold that read the deltas before the commit.
is($deltas->(), '0', 'nothing pending before the held lock');
my $holder = $node->background_psql('cf');
$holder->query_safe('BEGIN');
$holder->query_safe('SELECT pdb_count_store_compact()');
$node->safe_psql('cf', $insert_wide->(120000, 'CFs'));
is($deltas->(), '4100', 'a commit that finds the lock held skips its fold');
$holder->query_safe('COMMIT');
$holder->quit;
is($deltas->(), '4100', 'and the holder, which read the deltas before it, folds none of them');
is($counted->('CFs%'), '4100', 'the counts are right while the rows wait');
is($node->safe_psql('cf', 'SELECT pdb_count_store_compact() >= 4100'), 't',
   'the next fold takes them');
is($deltas->(), '0', 'and none is left');

# A graph that writes only relationships folds them at 4096 pending too.
$node->safe_psql('cf', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT 130000 + g, 'CF', ARRAY['CFe' || g] FROM generate_series(0, 4100) g;
    SELECT pdb_count_store_compact()});
$node->safe_psql('cf', q{
    BEGIN ISOLATION LEVEL REPEATABLE READ;
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 130000 + g, 130000, 'CF_REL' FROM generate_series(1, 4100) g;
    COMMIT});
is($node->safe_psql('cf', q{
       SELECT count(*) >= 4100 FROM pdb_triple_count_deltas WHERE rel_type = 'CF_REL'}),
   't', 'a REPEATABLE READ relationship commit leaves its deltas');
$node->safe_psql('cf', q{
    INSERT INTO pdb_edges (from_node, to_node, edge_type)
    SELECT 130000, 130000 + g, 'CF_REL' FROM generate_series(1, 4100) g});
is($node->safe_psql('cf', q{
       SELECT (SELECT count(*) FROM pdb_triple_count_deltas WHERE rel_type = 'CF_REL') || '/' ||
              (SELECT count(*) FROM pdb_edge_type_count_deltas d JOIN pdb_edge_types t
                  USING (type_id) WHERE t.edge_type = 'CF_REL') || '/' ||
              (SELECT count FROM pdb_edge_types WHERE edge_type = 'CF_REL')}),
   '0/0/8200', 'a READ COMMITTED relationship commit past the threshold folds every pending row');

is($node->safe_psql('postgres',
       q{SELECT count(*) FROM pg_stat_activity WHERE backend_type = 'pdb_csr_janitor'}),
   '0', 'and no janitor runs at the end');

$node->stop;
done_testing();
