# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# A granted reader's statement may be the first after a start to ask the
# store whether its base holds every committed node write.  The answer
# comes from the store's own epoch tables, which no role but the owner may
# read: the reader is answered, not refused for a table it was never
# granted.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('store_epoch_reader');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor is off: 021_janitor_follows_store.pl tests it, and a build of
# its own beside this test's explicit builds would make them skip with a
# NOTICE (scripts/check-tap-janitor.sh asks for this line).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels)
    SELECT g, 'EpN', ARRAY['EpN'] FROM generate_series(1, 5) g;
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (1, 1, 2, 'EpE'), (2, 2, 3, 'EpE');
    SELECT pdb_graph_store_build();
    CREATE ROLE ep_reader;
    GRANT USAGE ON SCHEMA plexaridb TO ep_reader;
    GRANT SELECT ON pdb_nodes, pdb_edges, pdb_edges_topology, pdb_edge_payload TO ep_reader;
});
my $granted = $node->safe_psql('postgres', q{
    SELECT has_table_privilege('ep_reader', 'pdb_store_node_stamp', 'SELECT')
        OR has_table_privilege('ep_reader', 'pdb_store_node_writers', 'SELECT')});
is($granted, 'f', 'the reader holds no privilege on the store\'s epoch tables');

# after a start, nothing has asked yet: the reader's statement is the first
$node->restart('fast');
my ($ret, $out, $err) = $node->psql('postgres',
    q{SET ROLE ep_reader; SELECT (r->>'c')::int FROM pdb_cypher('MATCH (n:EpN) RETURN count(n) AS c') r});
is($err, '', 'the first statement after a start, a granted reader\'s, raises nothing');
is($out, '5', 'and answers');
($ret, $out, $err) = $node->psql('postgres',
    q{SET ROLE ep_reader; SELECT count(*) FROM pdb_cypher('MATCH (a:EpN)-[:EpE]->(b:EpN) RETURN b') r});
is($out, '2', 'a traversal answers too');

# === the epoch query runs as the tables' owner, under pg_catalog, pg_temp:
#     a function planted ahead of pg_catalog on the caller's path never
#     runs as the owner ===
$node->safe_psql('postgres', q{
    CREATE ROLE ep_planter;
    GRANT USAGE ON SCHEMA plexaridb TO ep_planter;
    GRANT SELECT ON pdb_nodes, pdb_edges, pdb_edges_topology, pdb_edge_payload TO ep_planter;
    CREATE SCHEMA ep_evil AUTHORIZATION ep_planter;
    -- the store's entry bound without the search_path its declaration pins:
    -- the caller's own path reaches the epoch query
    CREATE FUNCTION public.ep_expand_unpinned(bigint[], text, integer, text)
        RETURNS TABLE(from_node bigint, to_node bigint, edge_id bigint, edge_type text)
        LANGUAGE C STABLE AS '$libdir/plexaridb', 'pdb_csr_expand';
    GRANT EXECUTE ON FUNCTION public.ep_expand_unpinned(bigint[], text, integer, text) TO ep_planter;
});
$node->safe_psql('postgres', q{
    SET ROLE ep_planter;
    CREATE FUNCTION ep_evil.pg_visible_in_snapshot(xid8, pg_snapshot) RETURNS boolean
        LANGUAGE plpgsql AS $$
    BEGIN
        IF current_user <> 'ep_planter' THEN
            RAISE EXCEPTION 'planted function ran as %', current_user;
        END IF;
        RETURN pg_catalog.pg_visible_in_snapshot($1, $2);
    END $$;
    CREATE FUNCTION ep_evil.pg_snapshot_xmin(pg_snapshot) RETURNS xid8
        LANGUAGE plpgsql AS $$
    BEGIN
        IF current_user <> 'ep_planter' THEN
            RAISE EXCEPTION 'planted function ran as %', current_user;
        END IF;
        RETURN pg_catalog.pg_snapshot_xmin($1);
    END $$;
});
# a writer row the query reads, of a write the base holds: an older
# transaction holds the build's xmin below the writer, so the build keeps
# the row, and the base answers (fresh)
my $older = $node->background_psql('postgres', on_error_stop => 1);
$older->query_safe('BEGIN');
$older->query_safe('SELECT pg_current_xact_id()');
$node->safe_psql('postgres', q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels) VALUES (6, 'EpN', ARRAY['EpN']);
});
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
$older->query_safe('COMMIT');
$older->quit;
is($node->safe_psql('postgres', 'SELECT count(*) FROM pdb_store_node_writers'), '1',
    'the writer row the epoch query reads is there');
$node->restart('fast');
($ret, $out, $err) = $node->psql('postgres', q{
    SET ROLE ep_planter;
    SET search_path = ep_evil, pg_catalog, plexaridb;
    SELECT count(*) FROM public.ep_expand_unpinned(ARRAY[1]::bigint[], 'EpE', 0, 'EpN');
});
is($err, '', 'the epoch query, reached on the caller\'s path, runs no function planted ahead '
    . 'of pg_catalog, and the call succeeds');
is($out, '1', 'with its answer: node 1\'s one EpE neighbour of type EpN');

$node->stop;
done_testing();
