# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# A connection's first statement is priced.  The planner support
# functions of the store read the mapped header and its sections and, in
# a backend that has mapped nothing, the statistics block the database's
# slot in shared memory holds, instead of leaving the planner its default
# estimate for a set-returning function.  Every safe_psql
# below is its own psql process, so its statement is the first and only
# one of a fresh backend: the case a connection pool hides and a one-shot
# statement, a cron job or a benchmark that spawns a process per
# iteration does not.  The fixture is a hub of known out-degree, so the
# typed mean (edges of the type over the source side's population) is an
# exact figure to assert; a second hub and a rebuild in one connection
# change what the next fresh connection sees.
use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('coldplan');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor (the background worker that builds the store after writes)
# has a TAP test of its own: a build of its own beside this test's explicit
# builds would skip them with a NOTICE (check-tap-janitor.sh holds every
# store-building TAP test to this).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
# The last case below folds the delta into a segment, which needs the
# segmented store on.
$node->append_conf('postgresql.conf', "plexaridb.segmented_store = on");
# The estimates asserted are a cluster's with no statistics: autovacuum
# analyzes the graph tables once enough of them changed, and an ANALYZE
# mid-test would hand pdb_friends_within's typed model its most-common-value
# (MCV) statistics.
$node->append_conf('postgresql.conf', "autovacuum = off");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# One hub (type V20Hub) with 20 V20LIKES edges into 40 leaves; the build
# publishes the base, and the read that follows maps it in this backend,
# which fills the shared block.
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (920001, 'V20Hub', ARRAY['V20Hub'], '{}'::jsonb);
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    SELECT 920100 + g, 'V20Leaf', ARRAY['V20Leaf'], '{}'::jsonb
    FROM generate_series(1, 40) g;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 921000 + g, 920001, 920100 + g, 'V20LIKES'
    FROM generate_series(1, 20) g;
    SELECT pdb_graph_store_build();
    SELECT count(*) FROM pdb_csr_expand(ARRAY[920001::bigint], 'V20LIKES', 0);
});

# The row estimate of a statement's plan, planned by a fresh backend as
# its first statement.
my $plan_rows = sub {
    my ($sql) = @_;
    my $json = $node->safe_psql('postgres', "EXPLAIN (FORMAT JSON) $sql");
    my ($rows) = $json =~ /"Plan Rows":\s*(\d+)/;
    return $rows;
};

my $expand = q{SELECT * FROM pdb_csr_expand(ARRAY[920001::bigint], 'V20LIKES', 0)};
my $rows = $plan_rows->($expand);
is($rows, 20,
   "a fresh connection prices the hub's expansion by the type's mean (20 edges, one hub)");

# pdb_friends_within, the same way: its typed model needs MCV statistics
# the fresh cluster does not have, so its untyped model answers -- from
# the shared block's header figures, not the default.
my $fw = $plan_rows->(q{SELECT * FROM pdb_friends_within(920001::bigint, 1, 'V20LIKES')});
isnt($fw, 1000, 'a fresh connection prices pdb_friends_within, not the SRF default');
cmp_ok($fw, '<=', 5, 'the untyped model over 41 nodes and 20 edges prices a hop at a few rows');

# The store reports the block as the source a fresh backend would read.
like($node->safe_psql('postgres', 'SELECT pdb_graph_store_info()'),
     qr/plan_stats=shared/, 'pdb_graph_store_info reports the shared statistics');

# A second hub with 40 edges and a rebuild in one connection: the typed
# mean becomes 60 edges over 2 hubs, and the next fresh connection sees it.
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (920002, 'V20Hub', ARRAY['V20Hub'], '{}'::jsonb);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 922000 + g, 920002, 920100 + ((g - 1) % 40) + 1, 'V20LIKES'
    FROM generate_series(1, 40) g;
    SELECT pdb_graph_store_build();
    SELECT count(*) FROM pdb_csr_expand(ARRAY[920002::bigint], 'V20LIKES', 0);
});
$rows = $plan_rows->($expand);
is($rows, 30, 'after a rebuild the fresh connection prices by the new tally (60 edges, two hubs)');

# A rebuild with NO read after it: the builder itself keys the
# block to the build it has just published, so the next fresh connection
# prices by the new tally without any backend mapping the base first.
# 40 more edges on the second hub: 100 over two hubs.
$node->safe_psql('postgres', q{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 923000 + g, 920002, 920100 + ((g - 1) % 40) + 1, 'V20LIKES'
    FROM generate_series(1, 40) g;
    SELECT pdb_graph_store_build();
});
$rows = $plan_rows->($expand);
is($rows, 50, 'a rebuild with no read after it: the builder keyed the block, the fresh connection prices by the new tally (100 edges, two hubs)');

# A minor fold with NO read after it: the fold stamps the slot's
# build time while the base -- and every statistic the block holds -- is
# unchanged; the folding backend re-keys the block, so the next fresh
# connection is still priced by the base's tally (50), not defaulted.
my $folded = $node->safe_psql('postgres', q{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    SELECT 924000 + g, 920001, 920100 + ((g - 1) % 40) + 1, 'V20LIKES'
    FROM generate_series(1, 10) g;
    SELECT pdb_graph_store_minor_fold();
});
cmp_ok($folded, '>', 0, 'the fold wrote a segment');
$rows = $plan_rows->($expand);
is($rows, 50, 'a fold with no read after it: the fresh connection is still priced by the base tally, not the default');

$node->stop;
done_testing();
