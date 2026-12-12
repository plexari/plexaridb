#!/usr/bin/env bash
#
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0
#
# ============================================================================
# The falsifying demo: what a stitched stack gets wrong, after every
# mitigation a competent team actually ships.
# ============================================================================
#
# Everything else in this repo ARGUES the single-snapshot moat. This runs it.
#
# TWO CLAIMS THIS DEMO DOES **NOT** MAKE, because both are false:
#
#   1. "A stitched stack leaks revoked data."  It does not, if it re-validates
#      each returned row against the graph store. That is cheap and standard.
#   2. "A stitched stack under-retrieves."  Not by itself — over-fetching
#      candidates (ask for M*k, re-validate, truncate to k) repairs it, and
#      that is the standard RAG mitigation.
#
# THE CLAIM THAT SURVIVES BOTH MITIGATIONS, and it is a measurable law:
#
#      Over-fetching by M returns a full page only while
#          M*k  >=  (candidates the concurrent writer invalidated) + k
#
#      The `+ k` matters: at M=3 below,
#      15 > 12 holds but the page is still short, because the survivors
#      are min(max(0, M*k - revoked), k) = 3, not 5.
#
#   You cannot size M in advance, because it depends on how much *someone
#   else* revoked while your query was in flight.
#
#   The shape of the failure across that boundary is the interesting part,
#   and it is measured in step 3 rather than asserted here. Far below the
#   boundary the answer is EMPTY — loud, and someone notices. Just below it
#   the answer is a PARTIAL page: plausible, correctly ranked, genuinely
#   readable results, fewer than were available, with nothing reporting the
#   shortfall. Over-fetching converts a loud failure into a silent one.
#
#   Step 3 below measures exactly that, on the same data, in one run.
#
# ASSERTIONS: this script exits non-zero if any contrast fails. A demo that
# cannot fail is not evidence: a passing assertion and one that cannot fail
# look identical in a green run.
#
# Usage:   ./examples/stitched_vs_snapshot_demo.sh
# Requires the plexaridb-dev container running.
# ============================================================================

set -uo pipefail

CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
# A DEDICATED database, like every sibling demo. pdb_ann_search() is GLOBAL:
# in a shared database, any unrelated node with an embedding competes for
# the top-k slots before the demo filters by id, and the demo fails.
DB="${PDB_DB:-stitched_vs_snapshot_demo}"
FAILURES=0

psql_q() { docker exec -i "$CONTAINER" psql -U postgres -d "$1" -q -t -A -c "$2" 2>&1; }
q()      { psql_q "$DB" "SET search_path = plexaridb, public; $1"; }

expect() {  # expect <label> <actual> <wanted>
    if [ "$2" = "$3" ]; then
        printf '    ✓ %s\n' "$1"
    else
        printf '    ✗ %s\n        got:    %s\n        wanted: %s\n' "$1" "$2" "$3"
        FAILURES=$((FAILURES + 1))
    fi
}

cleanup() { psql_q postgres "DROP DATABASE IF EXISTS $DB WITH (FORCE);" >/dev/null; }
trap cleanup EXIT
cleanup
psql_q postgres "CREATE DATABASE $DB;" >/dev/null
q "CREATE EXTENSION plexaridb;" >/dev/null

echo "============================================================"
echo " Stitched architecture vs one MVCC snapshot"
echo "============================================================"

# 20 documents on a similarity gradient, all readable by bob. Ordinary shape:
# a corpus with per-document permissions.
q "SELECT pdb_create_node(1,'User','{\"name\":\"bob\"}'::jsonb);
   DO \$\$ DECLARE i int; BEGIN
     FOR i IN 0..19 LOOP
       PERFORM pdb_create_node(100+i,'Doc', jsonb_build_object('title','d'||lpad(i::text,2,'0')));
       PERFORM pdb_create_edge(1, 100+i, 'CAN_READ');
       INSERT INTO pdb_node_embeddings (nid, embedding)
       VALUES (100+i, ARRAY[1.0 - i*0.04, i*0.04, 0.0]::real[])
       ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
     END LOOP;
   END \$\$;" >/dev/null

SEEDED=$(q "SELECT count(*) FROM pdb_edges WHERE from_node=1 AND edge_type='CAN_READ';")
expect "seeded 20 documents, all readable by bob" "$SEEDED" "20"

# The user asks for the best 5 matches.
K=5

# ---------------------------------------------------------------------------
# Step 1 — the naive stitched stack: vector store, then serve.
# ---------------------------------------------------------------------------
CAND=$(q "SELECT string_agg(node_id::text,',' ORDER BY similarity DESC)
          FROM pdb_ann_search(ARRAY[1.0,0.0,0.0]::real[],$K,'cosine','{}'::jsonb);")
echo ""
echo "  [step 1] vector store returns top-$K candidates (pre-revoke)"

# The concurrent write: a team is removed from a project, revoking bob's
# access to the 12 documents that happen to rank highest.
q "DELETE FROM pdb_edges
   WHERE from_node=1 AND to_node < 112 AND edge_type='CAN_READ';" >/dev/null
ENTITLED=$(q "SELECT count(*) FROM pdb_edges WHERE from_node=1 AND edge_type='CAN_READ';")
echo ""
echo "  *** concurrent writer revokes bob's access to 12 documents ***"
expect "bob is now entitled to 8 documents" "$ENTITLED" "8"

NAIVE=$(q "SELECT string_agg(n.properties->>'title',',' ORDER BY a.similarity DESC)
           FROM pdb_ann_search(ARRAY[1.0,0.0,0.0]::real[],$K,'cosine','{}'::jsonb) a
           JOIN pdb_nodes n ON n.node_id=a.node_id;")
echo ""
echo "  [naive stitched]  no re-validation      -> $NAIVE"
# The top-5 by similarity are d00..d04, ALL of which bob just lost. Asserting
# the exact string is stronger than counting matches: a count would pass if
# the query returned nothing, or returned different revoked documents.
expect "naive stitched LEAKS every revoked document it ranked" \
       "$NAIVE" "d00,d01,d02,d03,d04"

# ---------------------------------------------------------------------------
# Step 2 — re-validation. This is what a competent team ships, and it works:
# no revoked document is served. The demo asserts that it works.
# ---------------------------------------------------------------------------
revalidated() {  # revalidated <over-fetch multiplier>
    q "SELECT COALESCE(string_agg(t,',' ORDER BY sim DESC),'NONE') FROM (
         SELECT n.properties->>'title' t, a.similarity sim
         FROM pdb_ann_search(ARRAY[1.0,0.0,0.0]::real[],$(( K * $1 )),'cosine','{}'::jsonb) a
         JOIN pdb_nodes n ON n.node_id=a.node_id
         WHERE EXISTS (SELECT 1 FROM pdb_edges e
                       WHERE e.from_node=1 AND e.to_node=n.node_id
                         AND e.edge_type='CAN_READ')
         ORDER BY a.similarity DESC LIMIT $K) s;"
}

M1=$(revalidated 1)
echo "  [stitched + re-validation, no over-fetch] -> $M1"
# Assert the VALUE, not a grep count. `grep -c` returns 0 on empty input, so
# "no revoked document survives" would pass on an empty result set — a check
# that cannot distinguish "correctly filtered" from "nothing was tested".
# Here the whole candidate set was revoked, so the honest expectation is the
# literal NONE, which pins both facts at once.
expect "re-validation is SAFE: no revoked document survives" "$M1" "NONE"

# ---------------------------------------------------------------------------
# Step 3 — over-fetching, the standard fix for the above, and the boundary
# where it stops working. This is the heart of the demo.
# ---------------------------------------------------------------------------
TRUTH=$(q "SELECT string_agg(t,',' ORDER BY sim DESC) FROM (
             SELECT n.properties->>'title' t, a.similarity sim
             FROM pdb_ann_search(ARRAY[1.0,0.0,0.0]::real[],20,'cosine','{}'::jsonb) a
             JOIN pdb_nodes n ON n.node_id=a.node_id
             WHERE EXISTS (SELECT 1 FROM pdb_edges e
                           WHERE e.from_node=1 AND e.to_node=n.node_id
                             AND e.edge_type='CAN_READ')
             ORDER BY a.similarity DESC LIMIT $K) s;")

echo ""
echo "  ------------------------------------------------------------"
echo "  Over-fetch M candidates, re-validate, truncate to $K:"
for M in 1 2 3 4; do
    printf '    M=%s (fetch %2s) -> %s\n' "$M" "$(( K * M ))" "$(revalidated "$M")"
done
echo "    one snapshot    -> $TRUTH"
echo "  ------------------------------------------------------------"

M2=$(revalidated 2); M3=$(revalidated 3); M4=$(revalidated 4)
# The measured shape of the failure, asserted rather than described.
# M=1,2 return NOTHING; M=3 returns a PARTIAL page (silent under-retrieval,
# the harder failure to notice); only M=4 -- the entire corpus -- is correct.
expect "over-fetch M=1 returns NOTHING"           "$M1" "NONE"
expect "over-fetch M=2 returns NOTHING"           "$M2" "NONE"
expect "over-fetch M=3 UNDER-RETRIEVES (3 of $K)" \
       "$(echo "$M3" | tr ',' '\n' | grep -c .)" "3"
expect "over-fetch M=3 is silently short, not empty" \
       "$([ "$M3" != "NONE" ] && echo short)" "short"
expect "over-fetch M=4 finally matches the truth" "$M4" "$TRUTH"
expect "one snapshot returns a full page of $K"   "$(echo "$TRUTH" | tr ',' '\n' | grep -c .)" "$K"

echo ""
echo "  The law, measured above:"
echo ""
echo "    survivors = min(max(0, M*$K - revoked), $K)"
echo ""
echo "    so a FULL page needs  M*$K >= revoked + $K  =  12 + $K  =  17."
echo "    M=3 gives 15: past the revoked prefix, still short of a page."
echo ""
echo "  Here M=4 happens to be the entire 20-doc corpus, but that is a"
echo "  small-corpus artifact, not the general case: review measured a"
echo "  2000-doc corpus converging at 8%/32%/64% of it for 100/500/1200"
echo "  revoked. The cost is not always a full scan — it is always"
echo "  unbounded-in-advance. M cannot be sized ahead of time:"
echo "  it depends on how much SOMEONE ELSE revoked while the query was in"
echo "  flight."
echo ""
echo "  Note the shape of the failure across the boundary. Far below it"
echo "  (M=1,2) the answer is EMPTY — loud, and someone will notice. Just"
echo "  below it (M=3) the answer is a PARTIAL page: 3 plausible, correctly"
echo "  ranked, genuinely-readable results where $K were available. Nothing"
echo "  reports that it is short. That is the failure worth worrying about,"
echo "  and it is the one over-fetching converts the loud failure into."
echo ""
echo "  One snapshot needs no M. It asks once, at one instant, and is both"
echo "  safe and complete by construction."

# ---------------------------------------------------------------------------
# Scope of the guarantee, shown rather than claimed.
# ---------------------------------------------------------------------------
ISO=$(q "SHOW default_transaction_isolation;")
echo ""
echo "  Scope: this is Postgres MVCC — per STATEMENT under the default"
echo "         (default_transaction_isolation = $ISO), per TRANSACTION"
echo "         under REPEATABLE READ. Open REPEATABLE READ when a"
echo "         multi-statement workflow needs one instant."
expect "default isolation really is read committed" "$ISO" "read committed"
echo ""
echo "  A stitched stack cannot reach even the per-statement floor: its"
echo "  'one query' is two calls to two stores, so there is no instant for"
echo "  it to be consistent at, however the application is written."

echo ""
if [ "$FAILURES" -eq 0 ]; then
    echo "============================================================"
    echo " OK — every contrast held."
    echo "============================================================"
    exit 0
fi
echo "============================================================"
echo " FAIL — $FAILURES assertion(s) did not hold."
echo " This demo is falsifiable by design; a failure means the"
echo " behaviour changed, not that the script is broken."
echo "============================================================"
exit 1
