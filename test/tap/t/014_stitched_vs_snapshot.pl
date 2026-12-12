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
# The falsifying demo, as a regression guard.
#
# examples/stitched_vs_snapshot_demo.sh shows this contrast to a human; this
# asserts it on every run so the property cannot decay silently.
#
# TWO CLAIMS THIS TEST DELIBERATELY DOES **NOT** MAKE, because both are
# false:
#
#   1. "A stitched stack leaks revoked data."  It does not, if it
#      re-validates each returned row against the graph store.  Cheap,
#      standard, and asserted below to WORK.
#   2. "A stitched stack under-retrieves."  Not on its own — over-fetching
#      (ask for M*k candidates, re-validate, truncate to k) repairs it, and
#      that is the standard mitigation in retrieval-augmented generation
#      (RAG) pipelines.
#
# WHAT SURVIVES BOTH MITIGATIONS, and what this test pins:
#
#     survivors = min(max(0, M*k - revoked), k)
#
#     so a FULL page needs  M*k >= revoked + k, not merely M*k > revoked:
#     at M=3 below, 15 > 12 holds and the page is still short (3 of 5).
#
# M cannot be sized in advance — it depends on how much SOMEONE ELSE revoked
# while the query was in flight.  The failure shape across that boundary is
# the point: far below it the answer is EMPTY (loud), just below it the
# answer is a PARTIAL page (silent), and only at M=corpus-size is it right.
#
# Every assertion pins a VALUE, not a match count.  `grep`-style counting
# passes on empty output, which cannot distinguish "correctly filtered" from
# "nothing was tested".
# ============================================================================

my $node = PostgreSQL::Test::Cluster->new('primary');
$node->init;
# The edge topology is store-backed: its writes need the shared delta pool
# and its recovery the WAL resource manager, both of which exist only
# when plexaridb is preloaded, as every deployment must.
$node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
$node->start;
$node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
$node->safe_psql('postgres',
    'ALTER DATABASE postgres SET search_path = plexaridb, public');

my $K = 5;    # the page size the user asked for

# 20 documents on a similarity gradient, all readable by bob.
$node->safe_psql('postgres', q{
    SELECT pdb_create_node(1, 'User', '{"name": "bob"}'::jsonb);
    DO $$ DECLARE i int; BEGIN
      FOR i IN 0..19 LOOP
        PERFORM pdb_create_node(100+i, 'Doc',
                jsonb_build_object('title', 'd' || lpad(i::text, 2, '0')));
        PERFORM pdb_create_edge(1, 100+i, 'CAN_READ');
        INSERT INTO pdb_node_embeddings (nid, embedding)
        VALUES (100+i, ARRAY[1.0 - i*0.04, i*0.04, 0.0]::real[]);
      END LOOP;
    END $$;
});

is($node->safe_psql('postgres',
     "SELECT count(*) FROM pdb_edges WHERE from_node=1 AND edge_type='CAN_READ'"),
   '20', 'seeded 20 documents, all readable by bob');

# --- the concurrent write: bob loses the 12 highest-ranked documents -------
$node->safe_psql('postgres',
    "DELETE FROM pdb_edges WHERE from_node=1 AND to_node < 112 AND edge_type='CAN_READ'");
is($node->safe_psql('postgres',
     "SELECT count(*) FROM pdb_edges WHERE from_node=1 AND edge_type='CAN_READ'"),
   '8', 'concurrent writer leaves bob entitled to 8 documents');

# --- naive stitched: vector store, then serve. Leaks. ----------------------
my $naive = $node->safe_psql('postgres', qq{
    SELECT string_agg(n.properties->>'title', ',' ORDER BY a.similarity DESC)
    FROM pdb_ann_search(ARRAY[1.0,0.0,0.0]::real[], $K, 'cosine', '{}'::jsonb) a
    JOIN pdb_nodes n ON n.node_id = a.node_id;
});
$naive =~ s/^\s+|\s+$//g;
is($naive, 'd00,d01,d02,d03,d04',
   'naive stitched leaks every revoked document it ranked');

# --- stitched + re-validation, parameterised by over-fetch multiplier ------
sub revalidated {
    my ($m) = @_;
    my $k = $K * $m;
    my $r = $node->safe_psql('postgres', qq{
        SELECT COALESCE(string_agg(t, ',' ORDER BY sim DESC), 'NONE') FROM (
          SELECT n.properties->>'title' AS t, a.similarity AS sim
          FROM pdb_ann_search(ARRAY[1.0,0.0,0.0]::real[], $k, 'cosine', '{}'::jsonb) a
          JOIN pdb_nodes n ON n.node_id = a.node_id
          WHERE EXISTS (SELECT 1 FROM pdb_edges e
                        WHERE e.from_node=1 AND e.to_node=n.node_id
                          AND e.edge_type='CAN_READ')
          ORDER BY a.similarity DESC LIMIT $K) s;
    });
    $r =~ s/^\s+|\s+$//g;
    return $r;
}

my ($m1, $m2, $m3, $m4) =
    (revalidated(1), revalidated(2), revalidated(3), revalidated(4));

# Re-validation WORKS: the safety claim this test refuses to overstate.
is($m1, 'NONE', 're-validation is SAFE: no revoked document survives');

# The boundary. survivors = min(max(0, M*K - 12), K), so a full page needs
# M*K >= 12 + K = 17; M=3 gives 15 and is therefore short, not empty.
is($m2, 'NONE',
   'over-fetch M=2 (10 candidates) still returns nothing — 10 < 12');
is($m3, 'd12,d13,d14',
   'over-fetch M=3 (15 candidates) UNDER-RETRIEVES: 3 of 5, silently');
isnt($m3, 'NONE',
   'M=3 fails SILENTLY — a plausible short page, not an empty one');

# --- the same question, once, under one snapshot ---------------------------
my $truth = $node->safe_psql('postgres', qq{
    SELECT string_agg(t, ',' ORDER BY sim DESC) FROM (
      SELECT n.properties->>'title' AS t, a.similarity AS sim
      FROM pdb_ann_search(ARRAY[1.0,0.0,0.0]::real[], 20, 'cosine', '{}'::jsonb) a
      JOIN pdb_nodes n ON n.node_id = a.node_id
      WHERE EXISTS (SELECT 1 FROM pdb_edges e
                    WHERE e.from_node=1 AND e.to_node=n.node_id
                      AND e.edge_type='CAN_READ')
      ORDER BY a.similarity DESC LIMIT $K) s;
});
$truth =~ s/^\s+|\s+$//g;
is($truth, 'd12,d13,d14,d15,d16',
   'one snapshot is SAFE AND COMPLETE: a full page of 5, correctly ranked');

# M=4 is 20 candidates — the ENTIRE corpus. It matches only by abandoning
# retrieval, which is the point rather than a caveat.
is($m4, $truth,
   'over-fetch M=4 matches only because 4*K is the whole corpus');

# The contrast itself. Without this the assertions above could each hold
# while the two architectures happened to agree.
isnt($m3, $truth,
   'the two architectures genuinely disagree at a realistic over-fetch');

# --- scope of the guarantee, asserted rather than described ----------------
is($node->safe_psql('postgres', 'SHOW default_transaction_isolation'),
   'read committed',
   'scope: the default really is READ COMMITTED, so the floor is per-statement');

# Under REPEATABLE READ the guarantee spans statements: a reader holds its
# view across a concurrent revoke AND a concurrent embedding move.
my $rr_query = qq{
    SELECT COALESCE(string_agg(t, ',' ORDER BY sim DESC), 'NONE') FROM (
      SELECT n.properties->>'title' AS t, a.similarity AS sim
      FROM pdb_ann_search(ARRAY[1.0,0.0,0.0]::real[], 20, 'cosine', '{}'::jsonb) a
      JOIN pdb_nodes n ON n.node_id = a.node_id
      WHERE EXISTS (SELECT 1 FROM pdb_edges e
                    WHERE e.from_node=1 AND e.to_node=n.node_id
                      AND e.edge_type='CAN_READ')
      ORDER BY a.similarity DESC LIMIT $K) s;
};
my $reader = $node->background_psql('postgres');
$reader->query_safe('BEGIN ISOLATION LEVEL REPEATABLE READ');
my $rr_before = $reader->query_safe($rr_query);
$rr_before =~ s/^\s+|\s+$//g;

$node->safe_psql('postgres', q{
    BEGIN;
    DELETE FROM pdb_edges
     WHERE from_node=1 AND to_node=112 AND edge_type='CAN_READ';
    UPDATE pdb_node_embeddings SET embedding = ARRAY[0.0,0.0,1.0]::real[]
     WHERE nid = 113;
    COMMIT;
});

my $rr_after = $reader->query_safe($rr_query);
$rr_after =~ s/^\s+|\s+$//g;
is($rr_after, $rr_before,
   'REPEATABLE READ: one instant across BOTH stores, spanning statements');
$reader->query_safe('COMMIT');
$reader->quit;

# Discriminating half: the writer's change really landed, so the assertion
# above passed because the snapshot held rather than because nothing moved.
my $fresh = $node->safe_psql('postgres', $rr_query);
$fresh =~ s/^\s+|\s+$//g;
isnt($fresh, $rr_before,
   'a fresh snapshot sees the writer, so the reader was genuinely insulated');

$node->stop;
done_testing();
