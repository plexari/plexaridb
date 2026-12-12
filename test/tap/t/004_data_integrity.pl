# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('primary');
$node->init;
# The edge topology is store-backed: its writes need the shared delta pool
# and its recovery the WAL resource manager, both of which exist only
# when plexaridb is preloaded, as every deployment must.
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
# The extension installs into schema "plexaridb"; put it on the search_path so
# bare pdb_* calls resolve in every (new-session) safe_psql / background_psql.
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# === Test: Large batch insert with exact count verification ===

# Insert 1000 nodes
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(i, 'batch', ('{"batch_id": ' || i || '}')::jsonb)
    FROM generate_series(1, 1000) AS i
});

my $node_count = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
is($node_count, '1000', 'batch insert: exactly 1000 nodes created');

# Insert 5000 edges, five from each of the 1000 nodes, to node (i * 7) % 1000 + 1
$node->safe_psql('postgres', q{
    SELECT pdb_create_edge(
        ((i - 1) % 1000) + 1,
        ((i * 7) % 1000) + 1,
        'batch_edge'
    )
    FROM generate_series(1, 5000) AS i
});

my $edge_count = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_edges');
is($edge_count, '5000', 'batch insert: exactly 5000 edges created');

# === Test: Node deletion and data consistency ===

# Delete a subset of nodes
$node->safe_psql('postgres', q{
    DELETE FROM pdb_edges WHERE from_node <= 10 OR to_node <= 10;
    DELETE FROM pdb_nodes WHERE node_id <= 10;
});

my $remaining_nodes = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
is($remaining_nodes, '990', '10 nodes deleted, 990 remain');

# Verify no orphan edges referencing deleted nodes
my $orphan_edges = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_edges e
    WHERE NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.from_node)
       OR NOT EXISTS (SELECT 1 FROM pdb_nodes n WHERE n.node_id = e.to_node)
});
is($orphan_edges, '0', 'no orphan edges after node deletion');

# === Test: Concurrent writers ===

# Clean slate
$node->safe_psql('postgres', q{
    DELETE FROM pdb_edges;
    DELETE FROM pdb_nodes;
});

# Launch 3 background sessions inserting nodes simultaneously
my @bg_sessions;
for my $session_id (1..3) {
    my $bg = $node->background_psql('postgres');
    my $start = ($session_id - 1) * 100 + 1;
    my $end = $session_id * 100;
    $bg->query_safe(qq{
        SELECT pdb_create_node(i, 'concurrent', ('{"session": $session_id}'::jsonb))
        FROM generate_series($start, $end) AS i
    });
    push @bg_sessions, $bg;
}

# Clean up background sessions
for my $bg (@bg_sessions) {
    $bg->quit;
}

my $concurrent_count = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
is($concurrent_count, '300', 'concurrent insert: 300 nodes from 3 sessions');

# Verify each session's data
for my $session_id (1..3) {
    my $start = ($session_id - 1) * 100 + 1;
    my $end = $session_id * 100;
    my $session_nodes = $node->safe_psql('postgres', qq{
        SELECT COUNT(*) FROM pdb_nodes
        WHERE node_id >= $start AND node_id <= $end
    });
    is($session_nodes, '100', "session $session_id: all 100 nodes present");
}

# === Test: VACUUM doesn't corrupt data; VACUUM FULL is refused ===

# Add some edges
$node->safe_psql('postgres', q{
    SELECT pdb_create_edge(i, i + 1, 'chain')
    FROM generate_series(1, 299) AS i
});

my $pre_vacuum_nodes = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
my $pre_vacuum_edges = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_edges');

# The node table is store-backed (pdb_graph_am), as the topology is: a plain
# VACUUM is a no-op on both, and VACUUM FULL, which would rewrite the table
# into a new file, is refused -- the store keeps no file of the table's.
my ($vf_ret, $vf_out, $vf_err) = $node->psql('postgres', 'VACUUM FULL pdb_nodes');
isnt($vf_ret, 0, 'VACUUM FULL pdb_nodes: refused');
like($vf_err, qr/VACUUM FULL and CLUSTER are not supported/,
     'VACUUM FULL pdb_nodes: the refusal names the operation');
$node->safe_psql('postgres', 'VACUUM pdb_nodes');
$node->safe_psql('postgres', 'VACUUM pdb_edges_topology');

my $post_vacuum_nodes = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
my $post_vacuum_edges = $node->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_edges');

is($post_vacuum_nodes, $pre_vacuum_nodes, 'VACUUM: node count unchanged');
is($post_vacuum_edges, $pre_vacuum_edges, 'VACUUM: edge count unchanged');

# Verify data content after VACUUM
my $sample_node = $node->safe_psql('postgres', q{
    SELECT node_type FROM pdb_nodes WHERE node_id = 50
});
is($sample_node, 'concurrent', 'VACUUM: node data intact');

# === Test: Transaction isolation ===

# Reader session starts a repeatable-read transaction
my $reader = $node->background_psql('postgres');
$reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
my $snap_count = $reader->query_safe('SELECT COUNT(*) FROM pdb_nodes');

# Writer adds nodes in a separate transaction
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(i, 'isolation_test')
    FROM generate_series(500, 510) AS i
});

# Reader should still see old count (repeatable read snapshot)
my $reader_count = $reader->query_safe('SELECT COUNT(*) FROM pdb_nodes');
$reader->query_safe('COMMIT');
$reader->quit;

# Trim whitespace from query results for comparison
$snap_count =~ s/^\s+|\s+$//g;
$reader_count =~ s/^\s+|\s+$//g;
is($reader_count, $snap_count,
   'transaction isolation: reader sees consistent snapshot');

# Writer's data is visible after reader's transaction
my $final = $node->safe_psql('postgres', q{
    SELECT COUNT(*) FROM pdb_nodes WHERE node_id >= 500 AND node_id <= 510
});
is($final, '11', 'writer data visible after reader commits');

# === Test: TRUNCATE pdb_nodes empties the tables that name a node ===
# pdb_nodes is on the store's table access method, where no foreign key can
# reference it.  The tables that name a node check the reference themselves,
# and pdb_nodes's TRUNCATE empties them, as TRUNCATE ... CASCADE over foreign
# keys would.  The store's truncate empties the whole store and cannot be
# rolled back, which is why this runs on a cluster of its own and not in a
# regression database.  The four tables here are the core schema's; the
# fifth, pdb_external_ids, comes with a runtime module this cluster does not
# load, and the regression suite's table access method test covers it.
$node->safe_psql('postgres', q{
    INSERT INTO pdb_node_fulltext_indexes (index_name, config, property_names)
    VALUES ('t004_ft', 'english', ARRAY['t004prop']);
    INSERT INTO pdb_graphs (graph_name) VALUES ('t004_graph');
    INSERT INTO pdb_node_graphs (node_id, graph_id)
    SELECT 50, graph_id FROM pdb_graphs WHERE graph_name = 't004_graph';
    INSERT INTO pdb_node_embeddings (nid, embedding) VALUES (50, ARRAY[1, 0, 0]::real[]);
    INSERT INTO pdb_node_fulltext (nid, index_name, document)
    VALUES (50, 't004_ft', to_tsvector('english', 't004'));
    INSERT INTO pdb_mapped_node_map (graph_id, source_table, source_pk, node_id)
    VALUES (1, 't004_source', ARRAY['1'], 50);
});
my $refs_sql = q{
    SELECT string_agg(t || '=' || (n > 0)::text, ' ' ORDER BY t) FROM (
                  SELECT 'mapped_node_map' AS t, count(*) AS n FROM pdb_mapped_node_map
        UNION ALL SELECT 'node_embeddings', count(*) FROM pdb_node_embeddings
        UNION ALL SELECT 'node_fulltext', count(*) FROM pdb_node_fulltext
        UNION ALL SELECT 'node_graphs', count(*) FROM pdb_node_graphs) c
};
my $all_filled = 'mapped_node_map=true node_embeddings=true '
               . 'node_fulltext=true node_graphs=true';
(my $all_empty = $all_filled) =~ s/=true/=false/g;
is($node->safe_psql('postgres', $refs_sql), $all_filled,
   'TRUNCATE pdb_nodes: each table that names a node holds a row first');
$node->safe_psql('postgres', 'TRUNCATE pdb_nodes');
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes'), '0',
   'TRUNCATE pdb_nodes: the nodes are gone');
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_edges'), '0',
   'TRUNCATE pdb_nodes: the edges went with them');
is($node->safe_psql('postgres', $refs_sql), $all_empty,
   'TRUNCATE pdb_nodes: the tables that name a node are empty');

$node->stop;
done_testing();
