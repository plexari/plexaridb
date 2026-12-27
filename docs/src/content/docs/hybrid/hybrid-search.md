---
title: Hybrid Search
description: pdb_hybrid_search fuses full-text relevance, vector similarity, and graph degree centrality with Reciprocal Rank Fusion — in a single PostgreSQL query plan.
sidebar:
  order: 1
---

`pdb_hybrid_search(query, vector, k, graph_id)` ranks nodes by three signals, text
relevance, vector similarity and graph connectedness, and fuses the rankings with
Reciprocal Rank Fusion (RRF).

Text and vector are the usual two signals of hybrid search. PlexariDB adds **graph
degree** as a third: how many relationships a node has, a structural signal a vector
store does not hold. All three are read under one PostgreSQL MVCC snapshot; see
[snapshot consistency](/concepts/snapshot-consistency/).

## Where the functions come from

`pdb_hybrid_search` and `pdb_rerank` are defined in a SQL module
(`sql/modules/advanced/hybrid_search.sql`) that is part of the extension's install
script, so `CREATE EXTENSION plexaridb` creates them. Check that they are there:

```sql
SELECT to_regproc('plexaridb.pdb_hybrid_search') IS NOT NULL AS loaded;
```

## Signature

<!-- example: signature -->
```sql
pdb_hybrid_search(
    p_query     TEXT,
    p_vector    REAL[] DEFAULT NULL,
    p_k         INTEGER DEFAULT 10,
    p_graph_id  INTEGER DEFAULT 1
) RETURNS TABLE(
    node_id        BIGINT,
    node_label     TEXT,    -- the node's type/label
    node_name      TEXT,    -- properties->>'name'
    graph_score    FLOAT,
    vector_score   FLOAT,
    text_score     FLOAT,
    combined_score FLOAT
)
```

- `p_query`: the query text, parsed with `plainto_tsquery('english', ...)`, falling back
  to `websearch_to_tsquery` if that fails.
- `p_vector`: an optional query embedding, compared with the nodes' embeddings in
  `pdb_node_embeddings`. When it is NULL, only text finds candidates.
- `p_k`: how many rows to return.
- `p_graph_id`: the graph to search; `1` is the default graph.

The three `*_score` columns show each signal on its own, so you can see why a node
ranked where it did; `combined_score` is the fused score that orders the result.

## How it ranks

1. **Candidates.** Text and vector each pick their own top candidates: 20 times `p_k`,
   at least 200 and at most 50,000.
   - Text ranks with `ts_rank`. If a node full-text index is registered
     ([`pdb_fulltext_create_index`](/hybrid/full-text/)), it reads that index; otherwise
     it renders each node's whole `properties` as text, which reads every node.
   - Vector ranks by cosine similarity. If [`pdb_vector_setup`](/hybrid/vector-search/#pgvector-integration)
     gave the embeddings a pgvector column, it orders by pgvector's cosine distance, which
     an HNSW or IVFFlat index on that column serves if it is built with
     `vector_cosine_ops`; otherwise it computes the cosine over every stored embedding.
   - A query that matches nothing by text and has no vector returns no rows.
2. **Graph degree.** For each candidate, the number of relationships it has in the
   graph, in either direction, divided by the largest candidate's.
3. **Fusion.** Each signal ranks the candidates, and Reciprocal Rank Fusion adds the
   ranks up (next section).

## Reciprocal Rank Fusion

Each signal produces an ordering. For node `n` with rank `r_s` in
signal `s`:

```text
combined_score(n) = Σ_s  1 / (k + r_s)
```

with `k = 60`, the usual constant (Cormack, Clarke and Büttcher, 2009). Why RRF
instead of averaging the scores:

- **No normalization needed.** Cosine similarity, `ts_rank` and degree are on different
  scales; RRF uses only ranks.
- **No tuning parameter.** `k = 60` flattens the rank curve so that small rank
  differences do not dominate.
- **A missing signal is handled.** A node absent from one signal's candidates ranks
  after every node in it.
- **Ties are broken by node id**, within a signal and in the combined score, so a search
  normally returns the same result while the data, indexes and settings stay the same. There
  is one exception: when the embeddings have a pgvector column, which of several equally
  distant ones at the candidate limit are kept is not fixed.

## Worked example

Three documents and two citations, the scenario of the regression test
`plexaridb_hybrid_search`:

```sql
SELECT pdb_create_node(4001, 'Document', '{"name": "ML Paper",
    "title": "Machine Learning Advances",
    "abstract": "Deep learning neural networks transform natural language processing and computer vision tasks."}'::jsonb);
SELECT pdb_create_node(4002, 'Document', '{"name": "DB Paper",
    "title": "Graph Database Performance",
    "abstract": "PostgreSQL extensions enable efficient graph traversal and pattern matching queries."}'::jsonb);
SELECT pdb_create_node(4003, 'Document', '{"name": "Fraud Report",
    "title": "Fraud Detection Systems",
    "abstract": "Machine learning algorithms detect anomalous transaction patterns in financial networks."}'::jsonb);

-- The graph signal: citation edges between the documents
SELECT pdb_create_edge(4001, 4003, 'CITES', '{}'::jsonb);
SELECT pdb_create_edge(4003, 4002, 'CITES', '{}'::jsonb);
```

Search for "machine learning neural networks":

```sql
SELECT node_name FROM pdb_hybrid_search('machine learning neural networks', NULL, 1, 1);
```

```text
 node_name
-----------
 ML Paper
```

It matches the most query words. Switch the query:

```sql
SELECT node_name FROM pdb_hybrid_search('graph database PostgreSQL', NULL, 1, 1);
```

```text
 node_name
-----------
 DB Paper
```

Same three documents, ranked differently because the query shape
changed. To see why a node ranked where it did, select the per-signal
columns:

```sql
SELECT node_name, round(text_score::numeric, 4) AS text_score,
       round(graph_score::numeric, 2) AS graph_score,
       round(combined_score::numeric, 5) AS combined_score
FROM pdb_hybrid_search('machine learning', NULL, 5, 1);
```

```text
  node_name   | text_score | graph_score | combined_score
--------------+------------+-------------+----------------
 ML Paper     |     0.1815 |        0.50 |        0.04892
 Fraud Report |     0.0991 |        1.00 |        0.04892
```

The ML paper wins on text, the fraud report on degree (it cites one document and is
cited by another), and their fused scores tie; the node id puts the ML paper first. The
DB paper does not mention machine learning, so it is not a candidate.

## With a vector query

PlexariDB doesn't generate embeddings. Your application produces them
with whatever model fits and stores them in
`pdb_node_embeddings` (see
[vector search](/hybrid/vector-search/#storing-embeddings)). Pass the
query embedding as `p_vector`:

<!-- example: not-runnable binds the query text and vector from the application -->
```sql
-- :query_text and :query_vector are bound from the application
SELECT node_name, vector_score, combined_score
FROM pdb_hybrid_search(:query_text, :query_vector::real[], 10, 1);
```

Each signal covers a case the others miss:

- **Vector** matches documents whose *meaning* aligns with the query, even when no
  words match.
- **Text** catches word matches the embedding misses.
- **Graph** prefers well-connected nodes.

## Reranking with pdb_rerank

For workflows that already have a ranked candidate list,
`pdb_rerank(p_results JSONB, p_query TEXT, p_method TEXT DEFAULT 'rrf')`
re-orders a JSONB array and returns it with a `rerank_score` field added
to each element. It ships in the same SQL module. Three methods:

```sql
-- RRF over an existing ordering: score = 1/(60 + original_rank)
SELECT pdb_rerank('[{"node_id":1,"score":0.9},{"node_id":2,"score":0.5}]'::jsonb,
                  'my query', 'rrf');

-- Multiply each item's score by ln(degree + 2), degree from pdb_edges
SELECT pdb_rerank('[{"node_id":1,"score":0.9},{"node_id":2,"score":0.5}]'::jsonb,
                  'my query', 'graph_boost');

-- Greedy selection maximizing node_label diversity
SELECT pdb_rerank('[{"node_id":1,"score":0.9,"node_label":"Doc"},{"node_id":2,"score":0.5,"node_label":"Doc"}]'::jsonb,
                  'my query', 'diversity');
```

- **`rrf`** — applies RRF scoring to the existing order. Useful for
  combining pre-ranked lists.
- **`graph_boost`** — biases toward connected nodes (items need a
  `node_id` field) without recomputing the full hybrid search. Reads
  each item's existing `combined_score` or `score`.
- **`diversity`** — greedy MMR-style: picks from the least-represented
  `node_label` (or `label`) first, breaking ties by score. Useful when
  results all share one label.

Any other method name raises an error. An empty array returns `[]`.

## Tuning

All three signals weigh equally. The function has no settings (GUCs) and no
per-call thresholds.

For different weights, ask for a large `k` and re-rank it yourself from the
per-signal columns:

<!-- example: not-runnable binds the query text and vector from the application -->
```sql
WITH scored AS (
    SELECT *,
        1.0 / (60 + row_number() OVER (ORDER BY text_score   DESC)) AS rrf_t,
        1.0 / (60 + row_number() OVER (ORDER BY vector_score DESC)) AS rrf_v,
        1.0 / (60 + row_number() OVER (ORDER BY graph_score  DESC)) AS rrf_g
    FROM pdb_hybrid_search(:query, :vec, 1000, 1)
)
SELECT *, (2.0 * rrf_t + 1.5 * rrf_v + 1.0 * rrf_g) AS weighted_score
FROM scored ORDER BY weighted_score DESC LIMIT 10;
```

## Performance

The cost follows the candidates, not the graph, when the indexes exist:

- **Text** reads a registered full-text index's GIN. Without one it renders and parses
  every node's properties on each call, which grows with the graph; register an index
  with [`pdb_fulltext_create_index`](/hybrid/full-text/) for anything but a small graph.
- **Vector** uses pgvector's index once [`pdb_vector_setup`](/hybrid/vector-search/#pgvector-integration)
  has run and you have created one with `vector_cosine_ops`; until then, the query is
  compared with every stored embedding.
- **Degree** is counted for the candidates only, two lookups each.

A larger `p_k` raises the candidate count with it (20 per row returned, at most 50,000).

## Composition

`pdb_hybrid_search` is the **primitive**, not the workflow. Chunking,
ingestion, and prompt-assembly pipelines belong in application code.
Three patterns it composes into:

<!-- example: not-runnable binds the query text and vector from the application -->
```sql
-- 1. Retrieve, then traverse: hybrid-search seeds, passed to Cypher as a parameter
WITH seeds AS (
    SELECT node_id FROM pdb_hybrid_search(:q, :v, 25, 1)
)
SELECT * FROM pdb_cypher(
    'MATCH (n)-[:RELATED_TO*1..2]->(other) WHERE id(n) IN $seeds RETURN other.name AS name',
    jsonb_build_object('seeds', (SELECT jsonb_agg(node_id) FROM seeds)));

-- 2. Filter hybrid hits through a relational join (same snapshot)
SELECT h.* FROM pdb_hybrid_search(:q, :v, 100, 1) h
JOIN allowed_documents a ON a.node_id = h.node_id;

-- 3. Hybrid + rerank for label diversity
SELECT pdb_rerank(jsonb_agg(to_jsonb(h)), :q, 'diversity')
FROM pdb_hybrid_search(:q, :v, 50, 1) h;
```

Because everything is one PostgreSQL statement, the hybrid scoring, the
Cypher traversal, and any relational filter all read the same MVCC
snapshot — see [snapshot consistency](/concepts/snapshot-consistency/).

## See also

- [Vector search](/hybrid/vector-search/) — the standalone ANN family,
  pgvector acceleration, Cypher integration
- [Full-text search](/hybrid/full-text/) — full-text search on chosen properties,
  with a GIN index
- [Snapshot consistency](/concepts/snapshot-consistency/) — composing
  signals mid-Cypher with `pdb_sql`
- [Graph model](/concepts/graph-model/) — `pdb_nodes`, `pdb_edges`, and
  multi-graph scoping
