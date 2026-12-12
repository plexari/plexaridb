# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# Reads under row security answered from the store while fold segments
# hold relationship writes.  A segment's entries pass every snapshot, as
# the base's do, so the filtered readers merge them into a node's run and
# judge each entry as a base entry is judged: its type admitted and both
# its endpoints visible.  Each read runs with plexaridb.store_row_filter
# on and off; the answers must be the same rows, and the store must have
# answered (store_filter_admitted moved) for the walk and the level
# search; the one hop and the chain take the SQL form under segments, as
# they do for an unrestricted caller.  A segment edge to a node the role
# cannot see is never followed.

#
# plexaridb.segmented_store is SIGHUP-scoped, so this runs on a cluster of
# its own.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More;

my $node = PostgreSQL::Test::Cluster->new('row_filter_segments');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "plexaridb.segmented_store = on");
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
my $owner = sub { $node->safe_psql('postgres',
    "SET search_path = plexaridb, public, pg_catalog;\n" . $_[0]) };
my $role = sub { $node->safe_psql('postgres',
    "SET search_path = plexaridb, public, pg_catalog;\n" . $_[0],
    extra_params => ['-U', 'pdb_test_seg_t']) };

# Tenant t1 sees 1, 2, 3, 5, 6; tenant t2 owns 4 and 7.
$owner->(q{
    CREATE ROLE pdb_test_seg_t LOGIN;
    ALTER ROLE pdb_test_seg_t SET plexaridb.tenant_id = 't1';
    SELECT pdb_grant_tenant_access('pdb_test_seg_t');
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
        (58001, 'SegR', ARRAY['SegR'], '{"k": 1, "tenant_id": "t1"}'),
        (58002, 'SegR', ARRAY['SegR'], '{"k": 2, "tenant_id": "t1"}'),
        (58003, 'SegR', ARRAY['SegR'], '{"k": 3, "tenant_id": "t1"}'),
        (58004, 'SegR', ARRAY['SegR'], '{"k": 4, "tenant_id": "t2"}'),
        (58005, 'SegR', ARRAY['SegR'], '{"k": 5, "tenant_id": "t1"}'),
        (58006, 'SegR', ARRAY['SegR'], '{"k": 6, "tenant_id": "t1"}'),
        (58007, 'SegR', ARRAY['SegR'], '{"k": 7, "tenant_id": "t2"}');
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (958001, 58001, 58002, 'SEGR'),
        (958002, 58002, 58003, 'SEGR'),
        (958003, 58001, 58004, 'SEGR'),
        (958004, 58004, 58005, 'SEGR');
    SET client_min_messages = warning;
    SELECT pdb_enable_rls();
    SELECT pdb_graph_store_build();
});

# Written and committed after the build, then folded into a segment: a
# relationship to a visible node, one to a hidden node (and on from it),
# and a base relationship removed.
$owner->(q{
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
        (958010, 58001, 58005, 'SEGR'),
        (958011, 58005, 58006, 'SEGR'),
        (958012, 58001, 58007, 'SEGR'),
        (958013, 58007, 58003, 'SEGR');
    DELETE FROM pdb_edges WHERE edge_id = 958002;
});
ok($owner->('SELECT pdb_graph_store_minor_fold()') > 0,
   'the committed relationship writes fold into a segment');
like($owner->('SELECT pdb_graph_store_info()'), qr/delta_edge_pending=0/,
     'no relationship entry is left in the delta');

my %reads = (
    hop   => q{MATCH (a)-[:SEGR]->(b) WHERE id(a) = 58001 RETURN id(b)},
    hop2  => q{MATCH (a)-[:SEGR]->()-[:SEGR]->(c) WHERE id(a) = 58001 RETURN DISTINCT id(c)},
    walk  => q{MATCH (a)-[:SEGR*1..3]->(c) WHERE id(a) = 58001 RETURN DISTINCT id(c)},
    level => q{MATCH (a:SegR {k: 1})-[:SEGR*1..3]->(c) RETURN DISTINCT c.k},
);
my %want = (
    hop   => '{58002,58005}',
    hop2  => '{58006}',
    walk  => '{58002,58005,58006}',
    level => '{2,5,6}',
);
foreach my $shape (sort keys %reads) {
    my $q = $reads{$shape};
    my $agg = qq{SELECT coalesce(array_agg(v ORDER BY v), '{}')
                   FROM (SELECT (r -> (SELECT k FROM jsonb_object_keys(r) k LIMIT 1))::bigint AS v
                           FROM pdb_cypher(\$q\$$q\$q\$) r) s};
    my $out = $role->(qq{
        SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS m0 \\gset
        SELECT ($agg) AS on_answer \\gset
        SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :m0 AS md \\gset
        SET plexaridb.store_row_filter = off;
        SELECT :'on_answer' || '|' || ($agg)::text || '|' || (:md > 0)::text;
    });
    my ($on, $off, $merged) = split /\|/, $out;
    is($on, $off, "$shape: the store's answer under the filter equals the SQL form's");
    is($on, $want{$shape}, "$shape: the segment's writes are read, the hidden tenant's nodes are not");
    is($merged, 'true', "$shape: the store answered under the filter beside the segment")
        if $shape eq 'walk' || $shape eq 'level';
}

# A segment holding a property version of a built relationship: the walks
# read relationship columns from the base, so the segment is not merged
# and the walk takes the SQL form, with the same answer.
$owner->(q{SELECT pdb_graph_store_build()});
$owner->(q{UPDATE pdb_edges SET properties = '{"w": 1}' WHERE edge_id = 958010});
ok($owner->('SELECT pdb_graph_store_minor_fold()') > 0,
   'a relationship property version folds into a segment');
my $walk = q{SELECT coalesce(array_agg(r::text ORDER BY r::text), '{}')
               FROM pdb_cypher($q$MATCH (a)-[:SEGR*1..3]->(c) WHERE id(a) = 58001 RETURN DISTINCT id(c)$q$) r};
my $out = $role->(qq{
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint AS a0 \\gset
    SELECT ($walk) AS on_answer \\gset
    SELECT (pdb_expand_cache_stats() ->> 'store_filter_admitted')::bigint - :a0 AS ad \\gset
    SET plexaridb.store_row_filter = off;
    SELECT :'on_answer' || '|' || ($walk)::text || '|' || (:ad > 0)::text;
});
my ($pon, $poff, $pserved) = split /\|/, $out;
is($pon, $poff, 'beside a segment property version: the answer equals the SQL form\'s');
is($pserved, 'false', 'beside a segment property version: the walk takes the SQL form');

$node->stop;
done_testing();
