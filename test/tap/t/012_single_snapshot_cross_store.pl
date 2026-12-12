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

# ============================================================================
# Single-snapshot cross-store consistency.
#
# PlexariDB's positioning rests on one property: a hybrid query that traverses
# the graph AND joins a relational access control list (ACL) table runs
# under ONE Postgres MVCC
# snapshot.  A concurrent ACL revoke that commits AFTER a reader's snapshot is
# acquired is invisible to that reader EVERYWHERE — graph side and relational
# side alike.  There is no window where the graph topology disagrees with the
# ACL, the way a stitched (graph DB + relational DB) stack would have.
#
# 004_data_integrity proves repeatable-read isolation for graph-only reads.
# This test proves it for the CROSS-STORE query: graph traversal + relational
# ACL JOIN inside a single pdb_cypher() call.  That is the actual claim.
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('primary');
$node->init;
# The edge topology is store-backed: its writes need the shared delta pool
# and its recovery the WAL resource manager, both of which exist only
# when plexaridb is preloaded, as every deployment must.
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
# The janitor (the background worker that builds the store after writes)
# has a TAP test of its own: a build of its own beside this test's explicit
# builds would skip them with a NOTICE (check-tap-janitor.sh holds every
# store-building TAP test to this).
$node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
$node->start;

$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
# The extension installs into schema "plexaridb"; put it on the search_path so
# bare pdb_* calls resolve in every (new-session) safe_psql / background_psql.
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

# ---------------------------------------------------------------------------
# Native graph: one owner OWNS four documents.  A relational ACL grants the
# owner access to three of them.  node_id == the id the ACL references, so the
# cross-store JOIN is a clean id() IN (relational set).
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(1,   'Owner',    '{"name": "alice"}'::jsonb);
    SELECT pdb_create_node(101, 'Document', '{"title": "doc-A"}'::jsonb);
    SELECT pdb_create_node(102, 'Document', '{"title": "doc-B"}'::jsonb);
    SELECT pdb_create_node(103, 'Document', '{"title": "doc-C"}'::jsonb);
    SELECT pdb_create_node(104, 'Document', '{"title": "doc-D"}'::jsonb);
    SELECT pdb_create_edge(1, 101, 'OWNS');
    SELECT pdb_create_edge(1, 102, 'OWNS');
    SELECT pdb_create_edge(1, 103, 'OWNS');
    SELECT pdb_create_edge(1, 104, 'OWNS');

    CREATE TABLE acl_visible (viewer_id BIGINT NOT NULL, document_id BIGINT NOT NULL,
                              PRIMARY KEY (viewer_id, document_id));
    INSERT INTO acl_visible (viewer_id, document_id) VALUES (1, 101), (1, 102), (1, 103);
});

# The canonical hybrid query: docs alice owns AND is ACL-permitted to see,
# graph traversal + relational ACL JOIN under one snapshot.
my $hybrid_query = q{
    SELECT string_agg(j->>'title', ',' ORDER BY j->>'title')
    FROM pdb_cypher($cyp$
        MATCH (a:Owner)-[:OWNS]->(d:Document)
        WHERE id(a) = 1
          AND id(d) IN pdb_sql("SELECT document_id FROM acl_visible WHERE viewer_id = 1")
        RETURN d.title AS title
    $cyp$) AS f(j);
};

# Baseline: alice sees doc-A, doc-B, doc-C (doc-D is not in the ACL).
my $baseline = $node->safe_psql('postgres', $hybrid_query);
$baseline =~ s/^\s+|\s+$//g;
is($baseline, 'doc-A,doc-B,doc-C',
   'baseline: cross-store query returns the 3 ACL-permitted docs');

# ---------------------------------------------------------------------------
# The race.  A reader opens REPEATABLE READ and locks its snapshot by running
# the hybrid query once.  A separate writer THEN commits a relational ACL
# revoke (DELETE document_id 103).  The reader re-runs the SAME hybrid query.
#
# Single-snapshot guarantee: the reader must STILL see doc-C.  The revoke
# committed after the reader's snapshot, so it is invisible on BOTH the graph
# and relational sides of the JOIN — no leak, no torn read.
# ---------------------------------------------------------------------------
my $reader = $node->background_psql('postgres');
$reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');

# Lock the snapshot with the first read.
my $reader_before = $reader->query_safe($hybrid_query);
$reader_before =~ s/^\s+|\s+$//g;
is($reader_before, 'doc-A,doc-B,doc-C',
   'reader (pre-revoke snapshot): sees all 3 docs');

# Writer commits the ACL revoke in a separate transaction.
$node->safe_psql('postgres',
    'DELETE FROM acl_visible WHERE viewer_id = 1 AND document_id = 103');

# Reader re-runs under its locked snapshot — the revoke is invisible.
my $reader_after = $reader->query_safe($hybrid_query);
$reader_after =~ s/^\s+|\s+$//g;
is($reader_after, $reader_before,
   'single snapshot: concurrent ACL revoke invisible to reader (still sees doc-C)');

$reader->query_safe('COMMIT');
$reader->quit;

# ---------------------------------------------------------------------------
# A FRESH transaction (new snapshot) sees the post-revoke state: doc-C gone.
# Same query, same engine — the only thing that changed is the snapshot.
# ---------------------------------------------------------------------------
my $fresh = $node->safe_psql('postgres', $hybrid_query);
$fresh =~ s/^\s+|\s+$//g;
is($fresh, 'doc-A,doc-B',
   'fresh snapshot: post-revoke state — doc-C no longer visible');

# ---------------------------------------------------------------------------
# Symmetry: a GRAPH-side concurrent change is equally gated by the snapshot.
# A reader locks a snapshot; a writer deletes an OWNS edge; the reader's
# cross-store query is unchanged.  Graph and relational sides move together.
# ---------------------------------------------------------------------------
my $reader2 = $node->background_psql('postgres');
$reader2->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
my $r2_before = $reader2->query_safe($hybrid_query);
$r2_before =~ s/^\s+|\s+$//g;

# Writer removes the OWNS edge to doc-B on the GRAPH side.
$node->safe_psql('postgres', q{
    DELETE FROM pdb_edges WHERE from_node = 1 AND to_node = 102 AND edge_type = 'OWNS'
});

my $r2_after = $reader2->query_safe($hybrid_query);
$r2_after =~ s/^\s+|\s+$//g;
is($r2_after, $r2_before,
   'single snapshot: concurrent graph-edge delete invisible to reader');

$reader2->query_safe('COMMIT');
$reader2->quit;

# After the reader commits, the graph delete is visible to a fresh read.
my $final = $node->safe_psql('postgres', $hybrid_query);
$final =~ s/^\s+|\s+$//g;
is($final, 'doc-A',
   'fresh snapshot: post-delete state — only doc-A remains (B edge gone, C ACL-revoked)');

# ============================================================================
# The other two modalities.
#
# Everything above proves the snapshot property for GRAPH + RELATIONAL.  The
# claim is graph + vector + full-text search (FTS) + relational under one
# snapshot.  These subtests prove the vector and FTS legs in the same shape
# as the tests above: lock a snapshot, commit a change from a SEPARATE
# session, assert the reader is unmoved, then assert a FRESH snapshot sees
# it.
#
# That second half is what makes these discriminating rather than decorative.
# A reader that returns the same value because the writer silently failed
# would pass the first assertion; only the fresh-snapshot assertion proves the
# mutation actually landed.
#
# Deliberately NOT pgvector.  pdb_ann_search takes real[] and reports
# search_method = 'brute_force_simd' — the shipping default path.  A test that
# needed pgvector would prove something the default build does not do.
# ============================================================================

$node->safe_psql('postgres', q{
    SELECT pdb_create_node(201, 'Paper', '{"title": "paper-A", "body": "quantum entanglement research"}'::jsonb);
    SELECT pdb_create_node(202, 'Paper', '{"title": "paper-B", "body": "classical mechanics primer"}'::jsonb);
    INSERT INTO pdb_node_embeddings (nid, embedding) VALUES
        (201, ARRAY[1.0, 0.0, 0.0]::real[]),
        (202, ARRAY[0.0, 0.0, 1.0]::real[]);
});

# Nearest neighbour to [1,0,0].  k=1, so this returns exactly the winner --
# the assertion is about WHICH node wins, not about a score.
my $ann_query = q{
    SELECT node_id FROM pdb_ann_search(ARRAY[1.0, 0.0, 0.0]::real[], 1, 'cosine', '{}'::jsonb);
};

# Full-text over the 'body' property.  This is the (text[], text, text)
# overload -- property names FIRST -- which is the one the BUNDLED extension
# ships.  sql/modules/ adds a DISTINCT overload, (text, text, text, int), whose
# first argument is the query rather than the property list; it is not a
# superset of this one and it does not exist in a fresh CREATE EXTENSION
# cluster like the one this test builds.
my $fts_query = q{
    SELECT COALESCE(string_agg(node_id::text, ',' ORDER BY node_id), 'NONE')
    FROM pdb_fulltext_search_nodes(ARRAY['body']::text[], 'entanglement', 'english');
};

my $ann_base = $node->safe_psql('postgres', $ann_query);
$ann_base =~ s/^\s+|\s+$//g;
is($ann_base, '201', 'baseline: ANN nearest neighbour to [1,0,0] is paper-A');

my $fts_base = $node->safe_psql('postgres', $fts_query);
$fts_base =~ s/^\s+|\s+$//g;
is($fts_base, '201', 'baseline: full-text "entanglement" matches paper-A');

# ---------------------------------------------------------------------------
# Vector + FTS legs share one reader, because they must move together: the
# claim is that ALL FOUR modalities sit on one snapshot, not that each sits on
# a private consistent one.  One writer transaction changes both sides at
# once -- it swaps the embeddings AND removes the search term -- so the reader
# is asserting cross-modality consistency, not two independent facts.
# ---------------------------------------------------------------------------
my $reader3 = $node->background_psql('postgres');
$reader3->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');

# Anchor the reader's OWN baseline to literals before comparing anything to
# it.  The two baseline assertions above ran through safe_psql -- a
# different session, in a transaction that ended before reader3 existed --
# so they constrain the database's state before the change, not what THIS
# reader sees.  Without these two assertions the pair below would compare
# $x with $x, which passes for any value including 'NONE'.
my $r3_ann_before = $reader3->query_safe($ann_query);
$r3_ann_before =~ s/^\s+|\s+$//g;
is($r3_ann_before, '201',
   'reader (pre-swap snapshot): ANN nearest neighbour is paper-A');

my $r3_fts_before = $reader3->query_safe($fts_query);
$r3_fts_before =~ s/^\s+|\s+$//g;
is($r3_fts_before, '201',
   'reader (pre-update snapshot): full-text "entanglement" matches paper-A');

# Writer: swap the embeddings (so the ANN winner becomes paper-B) and strip
# the indexed term from paper-A (so the FTS match disappears entirely).
$node->safe_psql('postgres', q{
    BEGIN;
    UPDATE pdb_node_embeddings SET embedding = ARRAY[0.0, 0.0, 1.0]::real[] WHERE nid = 201;
    UPDATE pdb_node_embeddings SET embedding = ARRAY[1.0, 0.0, 0.0]::real[] WHERE nid = 202;
    UPDATE pdb_nodes SET properties = jsonb_set(properties, '{body}', '"classical only"')
     WHERE node_id = 201;
    COMMIT;
});

my $r3_ann_after = $reader3->query_safe($ann_query);
$r3_ann_after =~ s/^\s+|\s+$//g;
is($r3_ann_after, $r3_ann_before,
   'single snapshot: concurrent embedding swap invisible to reader (ANN still paper-A)');

my $r3_fts_after = $reader3->query_safe($fts_query);
$r3_fts_after =~ s/^\s+|\s+$//g;
is($r3_fts_after, $r3_fts_before,
   'single snapshot: concurrent text update invisible to reader (FTS still matches paper-A)');

$reader3->query_safe('COMMIT');
$reader3->quit;

# ---------------------------------------------------------------------------
# The discriminating half.  If these two did not change, the assertions above
# would be passing because nothing happened rather than because the snapshot
# held.
# ---------------------------------------------------------------------------
my $ann_fresh = $node->safe_psql('postgres', $ann_query);
$ann_fresh =~ s/^\s+|\s+$//g;
is($ann_fresh, '202',
   'fresh snapshot: post-swap state — ANN nearest neighbour is now paper-B');

my $fts_fresh = $node->safe_psql('postgres', $fts_query);
$fts_fresh =~ s/^\s+|\s+$//g;
is($fts_fresh, 'NONE',
   'fresh snapshot: post-update state — "entanglement" no longer matches anything');

# ---------------------------------------------------------------------------
# The node table's size in a session that has not mapped the store.  The
# planner asks for it before any scan, and ANALYZE sizes its sample from it.
# A session that answered from its own mapping, which it does not have yet,
# would tell the planner "one row" and sample nothing.  Every safe_psql
# below is a fresh session.
# ---------------------------------------------------------------------------
$node->safe_psql('postgres', 'SELECT pdb_graph_store_build()');
my $node_total = $node->safe_psql('postgres', 'SELECT count(*) FROM pdb_nodes');
$node_total =~ s/^\s+|\s+$//g;
cmp_ok($node_total, '>', 1, 'fresh session: the node table holds rows');

my $plan = $node->safe_psql('postgres',
    'EXPLAIN (FORMAT JSON) SELECT node_id FROM pdb_nodes');
my ($plan_rows) = $plan =~ /"Plan Rows":\s*(\d+)/;
is($plan_rows, $node_total,
   'fresh session: the first plan estimates the node count from the store header');

my $analyzed = $node->safe_psql('postgres', q{
    ANALYZE pdb_nodes;
    SELECT reltuples::bigint || ',' ||
           (SELECT count(*) FROM pg_stats
             WHERE schemaname = 'plexaridb' AND tablename = 'pdb_nodes'
               AND attname = 'node_id')
    FROM pg_class WHERE oid = 'plexaridb.pdb_nodes'::regclass;
});
$analyzed =~ s/^\s+|\s+$//g;
is($analyzed, "$node_total,1",
   'fresh session: ANALYZE pdb_nodes records the row count and a node_id statistic');

$node->stop;
done_testing();
