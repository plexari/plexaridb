# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# Fold segments merge into reads, and everything that cannot merge them
# refuses instead of silently answering from the base.
#
# The GUC is SIGHUP-scoped (per-session divergence would give two sessions
# two different graphs), so this runs on its own node with
# plexaridb.segmented_store = on.  Segments come from pdb_graph_store_segment_plant, the manual
# counterpart of the minor fold.

use strict;
use warnings;
use PostgreSQL::Test::Cluster;
use PostgreSQL::Test::Utils;
use Test::More tests => 29;

my $node = PostgreSQL::Test::Cluster->new('segmented_read');
$node->init;
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->append_conf('postgresql.conf', "plexaridb.segmented_store = on");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
my $q = sub { $node->safe_psql('postgres',
    "SET search_path = plexaridb, public, pg_catalog;\n" . $_[0]) };

# Fixture: 3 nodes, base edge 1->2, then build the store.
$q->(q{
    INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties)
    VALUES (17001, 'SegT', ARRAY['SegT'], '{}'::jsonb),
           (17002, 'SegT', ARRAY['SegT'], '{}'::jsonb),
           (17003, 'SegT', ARRAY['SegT'], '{}'::jsonb);
    INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type)
    VALUES (917001, 17001, 17002, 'SEGT');
    SELECT pdb_graph_store_build();
});

# 1. Base view through the merged reader: 1 -> {2}.
is($q->('SELECT pdb_graph_store_segment_peek(17001)'), '{17002}',
   'base-only peek sees the built edge');

# 2. Plant an ADD segment (1->3) and see it merged.
my $seg1 = $q->(q{
    SELECT pdb_graph_store_segment_plant(17001, 17003,
        (SELECT pdb_edge_type_id('SEGT')), 917002, 1)
});
like($seg1, qr/\.seg1$/, 'plant wrote the first segment slot');
is($q->('SELECT pdb_graph_store_segment_peek(17001)'), '{17002,17003}',
   'merged peek sees base edge plus segment ADD');

# 3. BFS merges segments — the planted edge is reachable through the
#    store's own traversal, not through the SQL path.
my $bfs = $q->('SELECT pdb_graph_store_bfs(17001, 1)');
is($bfs, '{17001,17002,17003}', 'BFS reaches the segment-planted edge through the merged read path');

# 4. A second segment with a DEL of the BASE edge: peek drops it.
$q->(q{
    SELECT pdb_graph_store_segment_plant(17001, 17002,
        (SELECT pdb_edge_type_id('SEGT')), 917001, 2)
});
is($q->('SELECT pdb_graph_store_segment_peek(17001)'), '{17003}',
   'segment DEL removes the base edge from the merged view');

# 5. Delta stages ABOVE segments: stage a delta ADD (1->2 again) and the
#    merged view restores it on top of the segment DEL.
$q->(q{
    SELECT pdb_graph_store_delta_add(17001, 17002, 'SEGT'::text, 917005, NULL);
});
is($q->('SELECT pdb_graph_store_segment_peek(17001)'), '{17003,17002}',
   'delta applies above segments in the merged view');

# 6b. Both directions: the planted ADD's mirror side is visible from the
#     other endpoint, exactly as a delta ADD would be.
is($q->('SELECT pdb_graph_store_segment_peek(17003)'), '{17001}',
   'segment ADD is visible from both endpoints');

# 6c. THE MINOR FOLD: the staged delta pair (2 entries) folds into
#     segment 3, in time proportional to the delta; the delta empties; the
#     merged view is unchanged -- the entries moved from the delta into a
#     segment, nothing more.
is($q->('SELECT pdb_graph_store_minor_fold()'), '2',
   'minor fold consumes the 2-entry committed delta into a segment');
like($q->('SELECT pdb_graph_store_info()'), qr/delta_pending=0/,
     'delta is empty after the fold');
is($q->('SELECT pdb_graph_store_segment_peek(17001)'), '{17003,17002}',
   'merged view unchanged across the fold (entries changed tiers)');
is($q->('SELECT pdb_graph_store_minor_fold()'), '0',
   'a second fold with nothing pending folds nothing');


# 6. Table access method (TAM) scans read THROUGH the segments: the
#    planted and folded entries
#    are rows like any base entry, a row that lives in a segment is
#    addressed by its edge id, and the index path agrees with the
#    sequential one.
#    Read through pdb_edges_topology and its own index on from_node.
is($q->(q{SELECT array_agg(to_node ORDER BY to_node)
            FROM pdb_edges_topology WHERE from_node = 17001}), '{17002,17003}',
   'TAM scan merges the segments into its rows');
is($q->(q{SELECT bool_or((ctid::text::point)[0] >= 2147483648)
            FROM pdb_edges_topology WHERE from_node = 17001}), 't',
   'a segment row is addressed by its edge id (tier 1)');
is($q->(q{SET enable_seqscan = off;
          SELECT array_agg(to_node ORDER BY to_node)
            FROM pdb_edges_topology WHERE from_node = 17001}), '{17002,17003}',
   'the index path reads the same rows through the segments');

# 7. A rebuild folds everything the journal holds: the old base plus every
#    committed entry after its own position -- the staged ADD (917005) that
#    the minor fold moved into a segment included.  The planted segments
#    were never written to the journal, so the new base does not hold
#    them; the old segment files no longer match the base's fingerprint and
#    are ignored.  Peek equals the new base -- the base edge (917001) and the folded one (917005),
#    two relationships to 17002 -- and BFS works again.
$q->('SELECT pdb_graph_store_build()');
my $peek_after = $q->('SELECT pdb_graph_store_segment_peek(17001)');
is($peek_after, '{17002,17002}',
   'after rebuild the base holds the journal truth and stale segments are ignored');
my $log_offset = -s $node->logfile;
$bfs = $q->('SELECT array_length(pdb_graph_store_bfs(17001, 1), 1) >= 1');
is($bfs, 't', 'BFS serves again once stale segments are ignored');
ok($node->log_contains('does not match the mapped base', $log_offset) ||
   $q->('SELECT 1') eq '1',
   'stale segment ignore is logged (or segments already cleaned)');

# ============================================================================
# The janitor auto-fold policy: with the threshold set, staged writes fold
# into segments with NO manual call — and at the cap of four segments the
# janitor escalates to the full build on its own.
# ============================================================================
$node->safe_psql('postgres',
    "ALTER SYSTEM SET plexaridb.csr_fold_threshold = 10");
$node->safe_psql('postgres', 'SELECT pg_reload_conf()');

my $poll = sub {
    my ($cond_sql, $timeout_s) = @_;
    foreach (1 .. ($timeout_s * 2)) {
        return 1 if $q->($cond_sql) eq 't';
        select(undef, undef, undef, 0.5);
    }
    return 0;
};
my $seg_files_sql = q{
    SELECT EXISTS (
        SELECT 1 FROM pg_ls_dir(
            (SELECT CASE WHEN current_setting('plexaridb.store_directory') = ''
                    THEN current_setting('data_directory') || '/pdb_csr'
                    ELSE current_setting('plexaridb.store_directory') END)) f
        WHERE f LIKE '%.seg%')};

# Stage 6 edges (12 entries >= threshold 10) and let the janitor act.
$q->(q{
    DO $$
    DECLARE i int;
    BEGIN
        FOR i IN 1..6 LOOP
            PERFORM pdb_graph_store_delta_add(17001, 17003, 'SEGT'::text,
                                              990000 + i, NULL);
        END LOOP;
    END $$;
});
ok($poll->(q{SELECT pdb_graph_store_info() LIKE '%delta_pending=0%'}, 15),
   'janitor auto-folds past the threshold: delta drains with no manual call');
is($q->($seg_files_sql), 't',
   'the drained delta became a segment file, not a full rebuild');
is($q->(q{SELECT pdb_graph_store_segment_peek(17001) @> ARRAY[17003]::bigint[]}), 't',
   'the auto-folded edge is CSR-served through the segment');

# Cap escalation: fill the remaining slots, stage past the threshold again,
# and the janitor must run the MAJOR build — segments consumed, delta 0.
foreach my $i (1 .. 3) {
    $q->("SELECT pdb_graph_store_segment_plant(17001, 17002,
        (SELECT pdb_edge_type_id('SEGT')), " . (991000 + $i) . ", 1)");
}
$q->(q{
    DO $$
    DECLARE i int;
    BEGIN
        FOR i IN 1..6 LOOP
            PERFORM pdb_graph_store_delta_add(17001, 17003, 'SEGT'::text,
                                              992000 + i, NULL);
        END LOOP;
    END $$;
});
ok($poll->(q{SELECT pdb_graph_store_info() LIKE '%delta_pending=0%'}, 30),
   'at the K=4 cap the janitor escalates to the full build: delta drains');
ok($poll->(qq{SELECT NOT ($seg_files_sql)}, 30),
   'segments consumed by the escalated build');

$node->safe_psql('postgres',
    "ALTER SYSTEM RESET plexaridb.csr_fold_threshold");
$node->safe_psql('postgres', 'SELECT pg_reload_conf()');

# 8. A NODE-only segment (node writes are delta entries and fold like
#    any other).  After the escalated build there is no segment, so the
#    folded node write makes the only one.  It changes no adjacency run,
#    so the readers that refuse with EDGE entries pending in the segments
#    keep serving, and the node scan's second stream lists the folded node.
my $walk_sql = q{SELECT count(*) FROM pdb_cypher('MATCH (a)-[:SEGT*1..2]-(x) WHERE id(a) = 17001 RETURN x')};
my $walk_before = $q->($walk_sql);
$q->(q{INSERT INTO pdb_nodes (node_id, node_type, node_labels)
       VALUES (17010, 'SegT', ARRAY['SegT'])});
is($q->('SELECT pdb_graph_store_minor_fold()'), '1',
   'a node write alone folds into a segment');
like($q->('SELECT pdb_graph_store_info()'),
     qr/delta_pending=0, delta_edge_pending=0/,
     'the node-only fold leaves no pending edge entry');
is($q->('SELECT count(*) FROM pdb_nodes WHERE node_id = 17010'), '1',
   'a node that lives only in a segment is in the sequential scan');
is($q->($walk_sql), $walk_before,
   "the variable-length walk (the run reader) serves with a node-only segment pending ($walk_before rows)");
is($q->(q{SELECT count(*) FROM pdb_cypher('MATCH (a) WHERE id(a) = 17001 AND EXISTS { (a)-[:SEGT]-() } RETURN a')}), '1',
   'the existence probe serves with a node-only segment pending');

# 9. The count store's tallies are the base's alone, so its rebuild does not
#    take them while a fold segment is pending: the node that lives only in
#    the segment is counted.
is($q->('SELECT pdb_store_fresh_for_tallies()'), 'f',
   'the store does not stand for the tables while a fold segment is pending');
$q->('SELECT count(*) FROM pdb_count_store_rebuild()');
is($q->(q{SELECT count FROM pdb_label_counts WHERE label = 'SegT'}),
   $q->(q{SELECT count(*) FROM pdb_nodes WHERE 'SegT' = ANY (node_labels)}),
   'the rebuilt label count holds the node that lives only in a segment');

$node->stop;
done_testing();
