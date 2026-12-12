# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Streaming replication durability for PlexariDB.
#
# Graph data rides standard Postgres streaming replication with no
# configuration of its own: the store's changes are WAL records of its own
# resource manager, which a standby's redo appends to its journal.  The
# standby's base is its own, built there.  This test verifies that against a
# real streaming standby:
#
#   1. Graph nodes and edges written on the primary REPLICATE to the standby
#      (WAL only, no PlexariDB-specific replication machinery).
#   2. A build on the standby, from the replicated rows, gives algorithm
#      results IDENTICAL to the primary's.
#   3. A later write on the primary catches up to the standby.
#
# docs/src/content/docs/operations/backups.md describes this to operators.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

# --- Primary: extension + a small graph ------------------------------------
my $primary = PostgreSQL::Test::Cluster->new('primary');
$primary->init(allows_streaming => 1);
# The edge topology is store-backed: its writes need the shared delta pool
# and its recovery the WAL resource manager, both of which exist only
# when plexaridb is preloaded, as every deployment must.
$primary->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor (the background worker that builds the store after writes)
# has a TAP test of its own: a build of its own beside this test's explicit
# builds would skip them with a NOTICE (check-tap-janitor.sh holds every
# store-building TAP test to this).
$primary->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$primary->start;

$primary->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$primary->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

$primary->safe_psql('postgres', q{
    SELECT pdb_create_node(1, 'person', '{"name": "Alice"}'::jsonb);
    SELECT pdb_create_node(2, 'person', '{"name": "Bob"}'::jsonb);
    SELECT pdb_create_node(3, 'person', '{"name": "Charlie"}'::jsonb);
    SELECT pdb_create_node(4, 'person', '{"name": "Diana"}'::jsonb);
    SELECT pdb_create_node(5, 'person', '{"name": "Eve"}'::jsonb);
    SELECT pdb_create_edge(1, 2, 'knows');
    SELECT pdb_create_edge(2, 3, 'knows');
    SELECT pdb_create_edge(3, 4, 'knows');
    SELECT pdb_create_edge(4, 5, 'knows');
    SELECT pdb_create_edge(5, 1, 'knows');
    SELECT pdb_create_edge(1, 3, 'knows');
});

# Build the store on the primary and capture algorithm results as the reference.
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $primary_pagerank = $primary->safe_psql('postgres', q{
    SELECT string_agg(node_id::text || ':' || round(pagerank_score::numeric, 4)::text, ',' ORDER BY node_id)
    FROM pdb_pagerank(0.85, 20, 10)
});
# BFS compared by reachable-node SET, not order, which depends on the order edges are stored in.
my $primary_bfs = $primary->safe_psql('postgres', q{
    SELECT array_agg(n ORDER BY n) FROM unnest(pdb_bfs_traversal(1, 3)) AS n
});

# --- Standby: stream from a base backup ------------------------------------
$primary->backup('bkp');
my $standby = PostgreSQL::Test::Cluster->new('standby');
$standby->init_from_backup($primary, 'bkp', has_streaming => 1);
$standby->start;

# Wait until the standby has replayed everything written so far.
my $lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);

# 1. The rows replicated.
my $sb_nodes = $standby->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
my $sb_edges = $standby->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_edges');
is($sb_nodes, '5', 'standby: 5 nodes replicated via WAL');
is($sb_edges, '6', 'standby: 6 edges replicated via WAL');

my $sb_alice = $standby->safe_psql('postgres',
    q{SELECT properties->>'name' FROM pdb_nodes WHERE node_id = 1});
is($sb_alice, 'Alice', 'standby: node properties replicated intact');

# 2. A build on the standby, from the replicated rows, matches the primary.
#    The store's files live under $PGDATA/pdb_csr, outside any relation, so a
#    build is not a database write and is permitted on a read-only standby.
$standby->safe_psql('postgres', 'SELECT pdb_graph_store_build()');

my $sb_pagerank = $standby->safe_psql('postgres', q{
    SELECT string_agg(node_id::text || ':' || round(pagerank_score::numeric, 4)::text, ',' ORDER BY node_id)
    FROM pdb_pagerank(0.85, 20, 10)
});
is($sb_pagerank, $primary_pagerank,
   'standby: CSR rebuilt from replicated heap gives identical PageRank');

my $sb_bfs = $standby->safe_psql('postgres', q{
    SELECT array_agg(n ORDER BY n) FROM unnest(pdb_bfs_traversal(1, 3)) AS n
});
is($sb_bfs, $primary_bfs,
   'standby: BFS reaches the same node set as the primary');

# 3. A later write on the primary catches up to the standby.
$primary->safe_psql('postgres', q{
    SELECT pdb_create_node(6, 'person', '{"name": "Frank"}'::jsonb);
    SELECT pdb_create_edge(5, 6, 'knows');
});
$lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);

my $sb_nodes2 = $standby->safe_psql('postgres', 'SELECT COUNT(*) FROM pdb_nodes');
is($sb_nodes2, '6', 'standby: subsequent primary write replicates (catchup)');

# 4. A node staged on the primary for its next build (the bulk loaders'
#    staging) is left alone by the standby's build: a standby cannot empty
#    the staging, so only the primary's build takes it in.
$primary->safe_psql('postgres', q{
    INSERT INTO pdb_nodes_staging (node_id, node_type, node_labels)
    VALUES (1301, 'person', ARRAY['person']);
});
$lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);
$standby->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($standby->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes_staging'), '1',
   "standby: its build leaves the primary's staged node alone");
$primary->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
is($primary->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes_staging'), '0',
   'primary: its build takes the staged node in and empties the staging');

# 4b. Reads under row security take the SQL path on a standby.  The store
#     serves them on a primary because every base it builds holds only
#     changes every open snapshot sees; a standby's base was not built
#     against the standby's snapshots, so the store's row filter refuses
#     there.  The answers match the SQL path's with the filter on or off,
#     and the filter admits no node.
$primary->safe_psql('postgres', q{
    CREATE ROLE pdb_test_rep_t LOGIN;
    ALTER ROLE pdb_test_rep_t SET plexaridb.tenant_id = 'ta';
    SELECT pdb_grant_tenant_access('pdb_test_rep_t');
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (1391, 'RepT', ARRAY['RepT'], '{"tenant_id": "ta"}'),
        (1392, 'RepT', ARRAY['RepT'], '{"tenant_id": "ta"}'),
        (1393, 'RepT', ARRAY['RepT'], '{"tenant_id": "tb"}');
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (91391, 1391, 1392, 'REPT'),
        (91392, 1391, 1393, 'REPT');
    SET client_min_messages = warning;
    SELECT pdb_enable_rls();
    SELECT pdb_graph_store_build();
});
$lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);
$standby->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $rls_read = q{
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS a0 \gset
    SELECT coalesce(array_agg(r::text ORDER BY r::text), '{}') AS on_answer
      FROM pdb_cypher('MATCH (a)-[:REPT]->(b) WHERE id(a) = 1391 RETURN id(b)') r \gset
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :a0 AS ad \gset
    SET plexaridb.store_row_filter = off;
    SELECT :'on_answer' || '|' || coalesce(array_agg(r::text ORDER BY r::text), '{}')::text || '|' || (:ad > 0)::text
      FROM pdb_cypher('MATCH (a)-[:REPT]->(b) WHERE id(a) = 1391 RETURN id(b)') r;
};
my ($p_on, $p_off, $p_served) = split /\|/,
    $primary->safe_psql('postgres', $rls_read, extra_params => ['-U', 'pdb_test_rep_t']);
is($p_on, $p_off, 'primary: the store answers a tenant role as the SQL form does');
is($p_served, 'true', 'primary: the store serves the tenant role');
my ($s_on, $s_off, $s_served) = split /\|/,
    $standby->safe_psql('postgres', $rls_read, extra_params => ['-U', 'pdb_test_rep_t']);
is($s_on, $p_on, 'standby: the tenant role reads the same rows');
is($s_on, $s_off, 'standby: the answer is the SQL form\'s');
is($s_served, 'false', 'standby: the store does not serve a read under row security');
$primary->safe_psql('postgres', q{
    SET client_min_messages = warning;
    SELECT pdb_disable_rls();
});

# 5. A write from a session scoped to a named graph reaches the standby.  The
#    store keeps one journal whatever graph a session reads, so a WAL record
#    names the store.  A record named after the session's graph would make
#    redo write the entry to a journal nothing reads, and the standby would
#    never see the edge.
$primary->safe_psql('postgres', q{
    SELECT pdb_create_graph('rep_named');
    SET plexaridb.current_graph = 'rep_named';
    SELECT pdb_create_node(1311, 'person', '{"name": "Grace"}'::jsonb);
    SELECT pdb_create_node(1312, 'person', '{"name": "Heidi"}'::jsonb);
    SELECT pdb_create_edge(1311, 1312, 'knows_named', '{"since": 2026}'::jsonb);
});
$lsn = $primary->lsn('insert');
$primary->wait_for_catchup($standby, 'replay', $lsn);
is($standby->safe_psql('postgres',
       q{SELECT count(*), max(properties->>'since') FROM pdb_edges WHERE edge_type = 'knows_named'}),
   '1|2026', 'standby: an edge written in a named graph session replicates, with its properties');
is($standby->safe_psql('postgres',
       q{SELECT count(*) FROM pdb_nodes WHERE node_id IN (1311, 1312)}),
   '2', 'standby: the nodes of a named graph session replicate');

$standby->stop;
$primary->stop;
done_testing();
