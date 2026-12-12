#!/bin/bash
# Copyright (c) The PlexariDB Authors
#
# This file is part of PlexariDB and is licensed under
# the Apache License 2.0. See LICENSE and NOTICE in the repository root.
#
# SPDX-License-Identifier: Apache-2.0

# Augment a loaded real-LDBC dataset with the two signals the SNB
# workload doesn't exercise: vector embeddings and full-text search.
#
# Why this exists — the LDBC IC queries measure pure graph traversal,
# which is the axis where a stitched (graph DB + vector DB + search
# engine) architecture can compete.  The single-snapshot moat only
# shows up when a query needs graph AND vector AND text AND relational
# predicates to agree on one consistent view of the data.  This script
# creates the data those queries need.
#
# What it adds to Post/Comment nodes (which carry real text in LDBC):
#   1. an embedding in pdb_node_embeddings (REAL[], 384-dim), from
#      properties->>'content'
#   2. a tsvector full-text search (FTS) index over the same content
#   3. an approximate-nearest-neighbour (ANN) index over the embeddings
#
# Embeddings are DETERMINISTIC pseudorandom by default (hash of the
# content string), not semantic.  That is deliberate and it is a real
# limitation: it exercises the *execution path and index behavior* at
# full scale without a GPU or a model-serving dependency, but the
# retrieved neighbors are not semantically meaningful.  For a
# customer-facing accuracy claim, re-run with EMBED_MODE=real, which
# shells out to a sentence-transformers encoder (see below).
#
# Usage:
#   ./bench/augment_ldbc_hybrid.sh sf10             # hash embeddings (fast)
#   EMBED_MODE=real ./bench/augment_ldbc_hybrid.sh sf10
#   EMBED_LIMIT=5000000 ./bench/augment_ldbc_hybrid.sh sf100
#
# Env:
#   EMBED_MODE   hash (default) | real (bench/.venv-embed; see the real
#                branch below for the install line; EMBED_RESTART=1 to
#                re-embed a hash-mode corpus from node_id 0)
#   EMBED_DIM    embedding dimensionality (default 384)
#   EMBED_BATCH  rows per batch in hash mode (default 500000): each batch
#                is its own statement and transaction, taken in node_id
#                order above the last id written, so a killed run resumes
#                where it stopped and the loop reports its progress.
#   ANN_WORKERS  max_parallel_maintenance_workers for the ANN build (4)
#   ANN_MAINT_MEM maintenance_work_mem for the ANN build (8GB)
#   EMBED_LIMIT  max nodes to embed (default 0 = all).  At the largest
#                scale factors the Post and Comment set runs to hundreds
#                of millions of rows, and embedding all of them takes
#                hundreds of gigabytes and hours.  Set a limit to embed
#                the most-connected subset instead.
#   PDB_CONTAINER / PDB_DATABASE  as in bench/load_ldbc.sh

set -euo pipefail

SF="${1:-sf10}"
CONTAINER="${PDB_CONTAINER:-plexaridb-dev}"
DB="${PDB_DATABASE:-plexaridb}"
EMBED_MODE="${EMBED_MODE:-hash}"
EMBED_DIM="${EMBED_DIM:-384}"
EMBED_LIMIT="${EMBED_LIMIT:-0}"
EMBED_BATCH="${EMBED_BATCH:-500000}"
ANN_WORKERS="${ANN_WORKERS:-4}"
ANN_MAINT_MEM="${ANN_MAINT_MEM:-8GB}"

PSQL="docker exec -i -e PGOPTIONS=-csearch_path=plexaridb,public,pg_catalog \
      $CONTAINER psql -U postgres -d $DB -v ON_ERROR_STOP=1"

echo "=== Augmenting LDBC $SF for hybrid benchmarking ==="
echo "    embed mode: $EMBED_MODE (${EMBED_DIM}-dim)"
echo "    embed limit: $([ "$EMBED_LIMIT" = 0 ] && echo 'all Post+Comment' || echo "$EMBED_LIMIT rows")"
echo

START_TIME=$(date +%s)

# ------------------------------------------------------------------
# 0. Sanity — refuse to run against an empty or unloaded graph.
#    Augmenting nothing silently produces a bench that measures
#    nothing, which is worse than failing here.
# ------------------------------------------------------------------
NODE_COUNT=$($PSQL -tAc "SELECT count(*) FROM pdb_nodes WHERE node_type IN ('Post','Comment')")
if [ "$NODE_COUNT" -lt 1000 ]; then
    echo "ERROR: only $NODE_COUNT Post/Comment nodes found." >&2
    echo "       Load the dataset first: ./bench/load_ldbc.sh $SF" >&2
    exit 1
fi
echo "Found $NODE_COUNT Post/Comment nodes to augment."

# ------------------------------------------------------------------
# 1. Full-text search column + index.
#
#    Stored generated column rather than an expression index: the
#    hybrid queries below project the tsvector alongside a rank, and
#    an expression index alone would recompute to_tsvector per row in
#    the projection.  Cost is disk; benefit is that FTS and the graph
#    walk read from the same heap tuple under one snapshot, which is
#    the property being demonstrated.
# ------------------------------------------------------------------
echo
echo "--- [1/4] Full-text search column ---"
# The node table is served by the graph store, which holds the node
# payload as typed columns: it takes no added column and no index.  The extension's full-text path is a
# registered index -- a row in pdb_node_fulltext_indexes, the documents
# in pdb_node_fulltext (one per node, built from properties->>'content'),
# the GIN over them -- which pdb_fulltext_create_index builds in one call
# (the long pole on first run).  The bench reads pdb_node_fulltext.document.
echo "    registering the 'content' full-text index (documents + GIN)..."
$PSQL <<'SQL'
SET maintenance_work_mem = '8GB';
SELECT pdb_fulltext_create_index('nodes', 'content', ARRAY['content']);
SQL

# ------------------------------------------------------------------
# 2. Embeddings.
#
#    hash mode: a deterministic 384-dim unit-ish vector derived from
#    md5 of the content.  Reproducible across runs and machines, which
#    matters because the bench compares medians across iterations.
#
#    real mode: batches content out to a sentence-transformers model.
#    Requires `pip install sentence-transformers` on the host and is
#    substantially slower; use EMBED_LIMIT to bound it.
# ------------------------------------------------------------------
echo
echo "--- [2/4] Embeddings ($EMBED_MODE) ---"

# Embeddings live in pdb_node_embeddings (nid, embedding REAL[]).
# pdb_vector_setup() adds a companion pgvector column (pgvector_embedding)
# to that table, backfills it, and installs a BEFORE INSERT/UPDATE trigger
# there that mirrors embedding into it.  Call setup FIRST so the trigger
# fills the column as the rows below are written, rather than a second
# pass over the table to backfill them.  This is also what puts the
# embeddings on the extension's supported pgvector path rather than a
# bench-private one.
echo "    ensuring pgvector column + sync trigger (pdb_vector_setup)..."
$PSQL -tAc "SELECT pdb_vector_setup($EMBED_DIM);"

if [ "$EMBED_MODE" = "hash" ]; then
    # Generate in-database: no round-trip, no Python dependency.
    # generate_series over the dim, seeded per-node by md5, gives a
    # stable pseudorandom vector.  Normalized so cosine similarity
    # behaves like a real embedding space (values in [-1, 1], unit norm).
    #
    # In batches of EMBED_BATCH rows taken in node_id order above the
    # last id written: one statement per batch, its own transaction, a
    # progress line each.  A killed run resumes from the largest embedded
    # id -- every run proceeds in id order, so everything below it is
    # done -- and the upsert keeps a re-run over a written range
    # harmless.  Each batch reads the node table's key index once; an
    # anti-join against the rows already written would grow with every
    # row written and scan the whole node table.
    #
    # The ANN index is dropped first: step 3 rebuilds it on every run
    # anyway, and HNSW maintained row by row through millions of inserts
    # costs far more than the one build.
    if $PSQL -tAc "SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_nodes_pgvector'" | grep -c 1 >/dev/null; then
        echo "    dropping the ANN index for the bulk load (step 3 rebuilds it)..."
        $PSQL -tAc "SELECT pdb_vector_index_drop();" >/dev/null
    fi
    LAST_ID=$($PSQL -tAc "SELECT COALESCE(max(nid), 0) FROM pdb_node_embeddings")
    DONE=0
    echo "    resuming above node_id $LAST_ID, $EMBED_BATCH rows a batch"
    while :; do
        BATCH=$EMBED_BATCH
        if [ "$EMBED_LIMIT" != "0" ]; then
            REMAINING=$(( EMBED_LIMIT - DONE ))
            [ "$REMAINING" -le 0 ] && break
            [ "$REMAINING" -lt "$BATCH" ] && BATCH=$REMAINING
        fi
        T0=$(date +%s)
        # -q: the SET's command tag would otherwise be the first word read.
        RES=$($PSQL -qtA <<SQL | tail -1
SET work_mem = '512MB';
WITH targets AS (
    SELECT n.node_id, coalesce(n.properties->>'content', '') AS content
    FROM pdb_nodes n
    WHERE n.node_type IN ('Post', 'Comment')
      AND n.node_id > $LAST_ID
    ORDER BY n.node_id
    LIMIT $BATCH
),
vecs AS (
    SELECT t.node_id,
           array_agg(
               -- md5(content || dim) -> deterministic float in [-1, 1]
               (('x' || substr(md5(t.content || ':' || d::text), 1, 8))::bit(32)::bigint
                 % 20000 - 10000)::real / 10000.0
               ORDER BY d
           ) AS raw
    FROM targets t
    CROSS JOIN generate_series(1, $EMBED_DIM) AS d
    GROUP BY t.node_id
),
normed AS (
    SELECT node_id,
           (SELECT array_agg((v / nrm)::real ORDER BY ord)
            FROM unnest(raw) WITH ORDINALITY AS u(v, ord),
                 LATERAL (SELECT sqrt(greatest((SELECT sum(x*x) FROM unnest(raw) AS x), 1e-9))) AS n(nrm)
           ) AS emb
    FROM vecs
),
ins AS (
    INSERT INTO pdb_node_embeddings (nid, embedding)
    SELECT node_id, emb FROM normed
    ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding
    RETURNING nid
)
SELECT count(*) || ' ' || COALESCE(max(nid), $LAST_ID) FROM ins;
SQL
)
        N=${RES%% *}
        LAST_ID=${RES##* }
        [ "${N:-0}" -eq 0 ] && break
        DONE=$(( DONE + N ))
        echo "    batch: $N rows through node_id $LAST_ID in $(( $(date +%s) - T0 ))s ($DONE this run, $(( $(date +%s) - START_TIME ))s elapsed)"
    done
    echo "    embedded $DONE rows this run"
else
    # real mode -- encode with a sentence-transformers model in the bench's
    # own environment (bench/.venv-embed: `python3 -m venv bench/.venv-embed
    # && bench/.venv-embed/bin/pip install torch --index-url
    # https://download.pytorch.org/whl/cpu sentence-transformers`), the
    # vectors written back through COPY in batches that resume from a
    # state file (bench/.embed_state).  EMBED_RESTART=1 begins at node_id
    # 0 again, which is how a hash-mode corpus is re-embedded in place.
    # The ANN index is dropped first, as in hash mode; step 3 rebuilds it.
    EMBED_PY="$(dirname "$0")/.venv-embed/bin/python"
    if [ ! -x "$EMBED_PY" ]; then
        echo "ERROR: EMBED_MODE=real needs the bench embedding environment:" >&2
        echo "       python3 -m venv bench/.venv-embed && bench/.venv-embed/bin/pip install torch --index-url https://download.pytorch.org/whl/cpu sentence-transformers" >&2
        exit 1
    fi
    if $PSQL -tAc "SELECT 1 FROM pg_indexes WHERE indexname = 'idx_pdb_nodes_pgvector'" | grep -c 1 >/dev/null; then
        echo "    dropping the ANN index for the bulk load (step 3 rebuilds it)..."
        $PSQL -tAc "SELECT pdb_vector_index_drop();" >/dev/null
    fi
    echo "    encoding with sentence-transformers (all-MiniLM-L6-v2, ${EMBED_BATCH} rows a batch)..."
    "$EMBED_PY" "$(dirname "$0")/embed_ldbc_content.py" \
        --container "$CONTAINER" \
        --database "$DB" \
        --dim "$EMBED_DIM" \
        --limit "$EMBED_LIMIT" \
        --batch "$EMBED_BATCH" \
        ${EMBED_RESTART:+--restart}
fi

# ------------------------------------------------------------------
# 3. ANN index over the embeddings.
#
#    Delegated to the extension's own pdb_vector_index_create(), which
#    builds the index on pdb_node_embeddings.pgvector_embedding, the
#    column the sync trigger maintains, and sizes ivfflat lists from
#    the row count itself.  Using
#    the shipped API (rather than a bench-private CREATE INDEX) means
#    this bench measures the same code path a customer gets.
#
#    HNSW is the default and the right choice for a read-heavy
#    benchmark: better recall/latency than ivfflat, at higher build
#    cost.  At the largest scale factors that build takes hours — set
#    ANN_TYPE=ivfflat to trade recall for build time.
# ------------------------------------------------------------------
echo
echo "--- [3/4] ANN index ---"
ANN_TYPE="${ANN_TYPE:-hnsw}"
EMBEDDED=$($PSQL -tAc "SELECT count(*) FROM pdb_nodes n JOIN pdb_node_embeddings ne ON ne.nid = n.node_id")
echo "    $EMBEDDED rows carry embeddings; index type = $ANN_TYPE"

if [ "$EMBEDDED" -gt 0 ]; then
    T0=$(date +%s)
    echo "    building ($ANN_WORKERS parallel workers, maintenance_work_mem $ANN_MAINT_MEM)..."
    # A parallel build keeps the graph in a dynamic shared-memory segment
    # of maintenance_work_mem bytes, which lives in the container's
    # /dev/shm (PDB_SHM_SIZE in the bench kit): ANN_MAINT_MEM above it
    # fails with "could not resize shared memory segment ... No space
    # left on device".  On that failure the build is retried serially,
    # where the graph lives in the backend's own memory instead.
    if $PSQL -tAc "SET maintenance_work_mem = '$ANN_MAINT_MEM';
                   SET max_parallel_maintenance_workers = $ANN_WORKERS;
                   SELECT pdb_vector_index_create($EMBED_DIM, 'cosine', '$ANN_TYPE');"; then
        echo "    ANN index built in $(( $(date +%s) - T0 ))s ($ANN_WORKERS workers)"
    elif [ "$ANN_WORKERS" != "0" ]; then
        echo "    parallel build failed (ANN_MAINT_MEM $ANN_MAINT_MEM may exceed /dev/shm); retrying serially..."
        T0=$(date +%s)
        $PSQL -tAc "SET maintenance_work_mem = '$ANN_MAINT_MEM';
                    SET max_parallel_maintenance_workers = 0;
                    SELECT pdb_vector_index_create($EMBED_DIM, 'cosine', '$ANN_TYPE');" \
            && echo "    ANN index built in $(( $(date +%s) - T0 ))s (serial)" \
            || echo "    NOTE: ANN index failed — exact scan still works, just slower."
    else
        echo "    NOTE: ANN index failed — exact scan still works, just slower."
    fi
fi

# ------------------------------------------------------------------
# 4. Supporting indexes + stats for the hybrid queries.
# ------------------------------------------------------------------
echo
echo "--- [4/4] Supporting indexes + ANALYZE ---"
# pdb_nodes gets no index here: the graph store serves its lookups.

$PSQL -c "ANALYZE pdb_nodes; ANALYZE pdb_node_embeddings; ANALYZE pdb_node_fulltext;"
$PSQL -c "ANALYZE pdb_edges_topology; ANALYZE pdb_edge_payload;"

ELAPSED=$(( $(date +%s) - START_TIME ))

echo
echo "=== Augmentation complete in ${ELAPSED}s ==="
$PSQL <<'SQL'
SELECT node_type,
       count(*)                                        AS nodes,
       count(ne.nid)                                   AS with_embedding,
       count(ft.nid) FILTER (WHERE ft.document != '')   AS with_fts
FROM pdb_nodes n
LEFT JOIN pdb_node_embeddings ne ON ne.nid = n.node_id
LEFT JOIN pdb_node_fulltext ft ON ft.nid = n.node_id AND ft.index_name = 'content'
WHERE node_type IN ('Post', 'Comment')
GROUP BY node_type
ORDER BY node_type;
SQL

echo
echo "Next: ./bench/run_hybrid.sh $SF"
