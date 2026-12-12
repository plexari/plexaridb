#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Single-snapshot hybrid benchmark — the moat query.
#
# The LDBC IC suite measures graph traversal, which a stitched
# architecture (graph DB + vector DB + search engine) can compete on by
# throwing hardware at each component.  This bench measures the thing it
# cannot do: graph + vector + full-text + relational predicates
# resolved against ONE MVCC snapshot, in one plan, with one visibility
# check.
#
# Prerequisites:
#   LOAD_CONTENT=1 ./bench/load_ldbc.sh sf10   # text must be loaded
#   ./bench/augment_ldbc_hybrid.sh sf10        # FTS + embeddings + ANN
#
# Usage:
#   ./bench/run_hybrid.sh [sf10] [iterations]
#
# What it reports, per query: median / p95 over N hot iterations after
# warm-up, plus the row count (so a "fast" query returning 0 rows is
# visibly not a win).

set -euo pipefail

SF="${1:-sf10}"
ITERS="${2:-5}"
CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="${PDB_DATABASE:-plexaridb}"
EMBED_DIM="${EMBED_DIM:-384}"

PSQL="docker exec -i -e PGOPTIONS=-csearch_path=plexaridb,public,pg_catalog \
      $CONTAINER psql -U postgres -d $DB -v ON_ERROR_STOP=1"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TS=$(date +%Y%m%d_%H%M%S)
OUT_DIR="$ROOT/bench/comparisons/results/hybrid_${SF}_${TS}"
mkdir -p "$OUT_DIR"

echo "=== Single-snapshot hybrid benchmark ($SF) ==="
echo "Iterations: $ITERS (after 2 warm-up runs)"
echo "Output:     $OUT_DIR"
echo

# ------------------------------------------------------------------
# Preflight — refuse to report numbers from an unaugmented database.
# A hybrid bench that silently runs without embeddings or FTS would
# produce plausible-looking timings that mean nothing.
# ------------------------------------------------------------------
# The full-text documents live in pdb_node_fulltext under the registered
# index 'content' (the node table is served by the graph store and holds
# no tsvector column); the embeddings in pdb_node_embeddings.
read -r N_EMB N_FTS <<<"$($PSQL -tAc "
    SELECT count(ne.nid),
           count(ft.nid) FILTER (WHERE ft.document != '')
    FROM pdb_nodes n
    LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
    LEFT JOIN pdb_node_fulltext ft ON ft.nid = n.node_id AND ft.index_name = 'content'
    WHERE n.node_type IN ('Post','Comment')" | tr '|' ' ')"

echo "Preflight: $N_EMB embedded, $N_FTS with FTS"
if [ "${N_EMB:-0}" -lt 1000 ] || [ "${N_FTS:-0}" -lt 1000 ]; then
    echo >&2
    echo "ERROR: dataset is not augmented for hybrid benchmarking." >&2
    echo "       embeddings=$N_EMB  fts=$N_FTS  (need >=1000 of each)" >&2
    echo >&2
    echo "  LOAD_CONTENT=1 ./bench/load_ldbc.sh $SF" >&2
    echo "  ./bench/augment_ldbc_hybrid.sh $SF" >&2
    exit 1
fi
echo

# Seed person.  Defaults to the real-LDBC workload's seed (933) so
# hybrid numbers line up with the IC numbers, but falls back to the
# highest-degree Person actually present when that id has no KNOWS
# edges — otherwise H1 traverses an empty neighborhood and reports a
# fast time for no work, which reads as a win and is not one.
SEED_PERSON="${SEED_PERSON:-}"
if [ -z "$SEED_PERSON" ]; then
    SEED_PERSON=$($PSQL -tAc "
        SELECT from_node FROM pdb_edges WHERE edge_type='KNOWS' AND from_node = 933
        UNION ALL
        SELECT from_node FROM pdb_edges WHERE edge_type='KNOWS'
        GROUP BY from_node ORDER BY 1 LIMIT 1" 2>/dev/null | sed -n '1p')
fi
SEED_DEGREE=$($PSQL -tAc "SELECT count(*) FROM pdb_edges WHERE edge_type='KNOWS' AND from_node=$SEED_PERSON")
if [ "${SEED_DEGREE:-0}" -eq 0 ]; then
    SEED_PERSON=$($PSQL -tAc "
        SELECT from_node FROM pdb_edges WHERE edge_type='KNOWS'
        GROUP BY from_node ORDER BY count(*) DESC LIMIT 1")
    SEED_DEGREE=$($PSQL -tAc "SELECT count(*) FROM pdb_edges WHERE edge_type='KNOWS' AND from_node=$SEED_PERSON")
fi
echo "Seed person: $SEED_PERSON ($SEED_DEGREE KNOWS edges)"
echo

# FTS probe term.  Derived from the corpus rather than hardcoded: a
# term that isn't present (or is an English stop word — "about" is one,
# and LDBC text is full of it) makes plainto_tsquery return an empty
# query that matches nothing, and the bench then reports a fast time
# for zero work.  ts_stat gives the most frequent real lexeme, which
# guarantees the FTS predicate has selectivity to work against.
FTS_TERM="${FTS_TERM:-}"
if [ -z "$FTS_TERM" ]; then
    FTS_TERM=$($PSQL -tAc "
        SELECT word FROM ts_stat(
            \$\$SELECT ft.document FROM pdb_node_fulltext ft
               WHERE ft.index_name = 'content'\$\$)
        ORDER BY ndoc DESC LIMIT 1" 2>/dev/null)
fi
if [ -z "$FTS_TERM" ]; then
    echo "ERROR: could not derive an FTS probe term from the corpus." >&2
    exit 1
fi
# The term is a lexeme read back from the corpus: it goes into every
# statement as a quoted literal (a quote doubled), never spliced raw.
FTS_LIT="'${FTS_TERM//\'/\'\'}'"
FTS_NDOC=$($PSQL -tAc "
    SELECT count(*) FROM pdb_node_fulltext ft
    WHERE ft.index_name = 'content'
      AND ft.document @@ plainto_tsquery('english',$FTS_LIT)")
echo "FTS probe term: '$FTS_TERM' (matches $FTS_NDOC docs)"
echo

# A fixed query vector, generated the same deterministic way the
# augmenter builds embeddings, so runs are reproducible.
QV="(SELECT array_agg((('x' || substr(md5('plexari-query-vector:' || d::text), 1, 8))::bit(32)::bigint % 20000 - 10000)::real / 10000.0 ORDER BY d) FROM generate_series(1,$EMBED_DIM) d)"

run_query() {
    local name="$1" sql="$2"
    printf '  %-34s ' "$name"

    local rows
    rows=$($PSQL -tAc "SELECT count(*) FROM ($sql) _q" 2>/dev/null || echo "ERR")

    # One session per query, as the LDBC harness runs: two untimed
    # warm-ups (pages into shared_buffers, and the graph store mapped
    # in the backend -- the planner's row estimates for the adjacency
    # primitives read the mapped header and give no estimate on a
    # connection's first statement, so a fresh psql per iteration would
    # time plans built without them), then the timed iterations.  Every statement
    # is planned afresh; no prepared statement is involved.
    #
    # Timing must go through stdin, not `psql -c`: backslash commands
    # like \timing are psql meta-commands and are a syntax error when
    # passed via -c (the server sees a literal backslash).
    local script times=()
    script="$sql;"$'\n'"$sql;"$'\n''\timing on'$'\n'
    for _ in $(seq 1 "$ITERS"); do script+="$sql;"$'\n'; done
    mapfile -t times < <(printf '%s' "$script" | $PSQL -tA 2>/dev/null \
                         | grep -oP 'Time: \K[0-9.]+')

    if [ ${#times[@]} -eq 0 ]; then
        echo "FAILED"
        echo "{\"query\":\"$name\",\"status\":\"failed\"}" >> "$OUT_DIR/results.jsonl"
        return
    fi

    read -r median p95 <<<"$(printf '%s\n' "${times[@]}" | sort -n | python3 -c "
import sys
v=[float(x) for x in sys.stdin if x.strip()]
v.sort()
def pct(p):
    return v[min(len(v)-1, int(round((len(v)-1)*p)))]
print(f'{pct(0.5):.2f} {pct(0.95):.2f}')
")"

    printf 'median %8s ms   p95 %8s ms   rows %s\n' "$median" "$p95" "$rows"
    echo "{\"query\":\"$name\",\"median_ms\":$median,\"p95_ms\":$p95,\"rows\":\"$rows\",\"iterations\":${#times[@]}}" \
        >> "$OUT_DIR/results.jsonl"
}

echo "--- Hybrid queries (graph + vector + FTS + relational) ---"

# H1 — the headline: 2-hop social graph, semantic similarity, full-text
# match, and a relational date predicate, all in one statement under one
# snapshot.  A stitched stack needs 3 round-trips and cannot guarantee
# the components agree on a single point in time.
#
# The neighbourhood walks the adjacency primitive, as the LDBC shapes
# do: the people the seed knows, then everyone who knows one of them
# (the seed included, as the edge self-join spelled it), then their
# messages by HAS_CREATOR into that set.  No DISTINCT over the messages:
# the store proves HAS_CREATOR source-functional, so distinct anchors
# give each message once.  The full-text and embedding tables are joined
# directly, so their column statistics price the joins; the expansion's
# own estimate comes from the store's per-type tallies and the array's
# producer, which is what lets the planner hash the neighbourhood's
# hundreds of thousands of messages against the matching documents
# instead of probing them one message at a time.
run_query "h1_graph_vector_fts_fused" "
WITH friends AS MATERIALIZED (
    SELECT COALESCE(array_agg(c.to_node), '{}'::bigint[]) AS ids
    FROM pdb_csr_expand(ARRAY[$SEED_PERSON::bigint], 'KNOWS', 0) c
),
friends_of_friends AS MATERIALIZED (
    SELECT COALESCE(array_agg(DISTINCT c.from_node), '{}'::bigint[]) AS ids
    FROM friends, pdb_csr_expand(friends.ids, 'KNOWS', 1) c
)
SELECT m.from_node AS node_id,
       1 - (ne.pgvector_embedding <=> ($QV)::vector($EMBED_DIM)) AS sim,
       ts_rank(ft.document, plainto_tsquery('english',$FTS_LIT)) AS text_rank
FROM friends_of_friends fof,
     pdb_csr_expand(fof.ids, 'HAS_CREATOR', 1) m
JOIN pdb_node_fulltext ft ON ft.nid = m.from_node AND ft.index_name = 'content'
                          AND ft.document @@ plainto_tsquery('english',$FTS_LIT)
JOIN pdb_node_embeddings ne ON ne.nid = m.from_node
ORDER BY sim DESC
LIMIT 20"

# H5 — graph-only baseline: the neighbourhood's messages, the walk H1
# starts from, counted.  With H2 and H3 it decomposes H1 into its three
# parts, so what the single statement costs over the sum of its parts is
# visible as a number and not a guess.
run_query "h5_graph_only_baseline" "
WITH friends AS MATERIALIZED (
    SELECT COALESCE(array_agg(c.to_node), '{}'::bigint[]) AS ids
    FROM pdb_csr_expand(ARRAY[$SEED_PERSON::bigint], 'KNOWS', 0) c
),
friends_of_friends AS MATERIALIZED (
    SELECT COALESCE(array_agg(DISTINCT c.from_node), '{}'::bigint[]) AS ids
    FROM friends, pdb_csr_expand(friends.ids, 'KNOWS', 1) c
)
SELECT count(*) AS messages
FROM friends_of_friends fof,
     pdb_csr_expand(fof.ids, 'HAS_CREATOR', 1) m"

# H2 — vector-only baseline over the same corpus.  Isolates ANN cost so
# H1's extra latency over H2 is attributable to the graph + FTS work.
run_query "h2_vector_only_baseline" "
SELECT n.node_id,
       1 - (ne.pgvector_embedding <=> ($QV)::vector($EMBED_DIM)) AS sim
FROM pdb_nodes n
JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
WHERE n.node_type IN ('Post','Comment')
ORDER BY ne.pgvector_embedding <=> ($QV)::vector($EMBED_DIM)
LIMIT 20"

# H3 — FTS-only baseline, same isolation logic as H2.
run_query "h3_fts_only_baseline" "
SELECT ft.nid AS node_id, ts_rank(ft.document, plainto_tsquery('english',$FTS_LIT)) AS r
FROM pdb_node_fulltext ft
WHERE ft.index_name = 'content'
  AND ft.document @@ plainto_tsquery('english',$FTS_LIT)
ORDER BY r DESC
LIMIT 20"

# H4 — the shipped fusion entry point (RRF over text + vector + degree).
# This is the API a customer calls, so it belongs in the numbers.
run_query "h4_pdb_hybrid_search_rrf" "
SELECT node_id, combined_score
FROM pdb_hybrid_search($FTS_LIT, ($QV)::real[], 20, 1)"

echo
echo "=== Done — results in $OUT_DIR/results.jsonl ==="
cat "$OUT_DIR/results.jsonl" 2>/dev/null || true
