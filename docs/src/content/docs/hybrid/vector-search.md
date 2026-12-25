---
title: Vector Search
description: Embedding storage for graph nodes, the pdb_vector_search / pdb_ann_search family, pgvector HNSW/IVFFlat acceleration, and Cypher CALL/YIELD integration.
sidebar:
  order: 2
---

Every graph node can carry an embedding. The vector search family ranks
nodes by similarity to a query vector:

- out of the box, by brute force with SIMD acceleration;
- with pgvector installed, through pgvector's HNSW or IVFFlat indexes.

The results are ordinary SQL rows. You can join them against the graph,
filter them relationally, or feed them back into a Cypher traversal, all
under the same MVCC snapshot.

These functions ship in the base extension; no module loading required.

## Storing embeddings

Embeddings live beside the node, in `pdb_node_embeddings`: one row per
node that has one, keyed by `nid` (the node's `node_id`), with the
vector in `embedding` (type `REAL[]`, any dimension). PlexariDB does
not generate embeddings — your application computes them and writes
them:

```sql
SELECT pdb_create_node(953001, 'Doc',
    '{"name": "Neural Nets Intro", "body": "Neural networks learn hierarchical representations from training data."}'::jsonb);
SELECT pdb_create_node(953002, 'Doc',
    '{"name": "Graph Storage", "body": "Adjacency lists and compressed sparse rows store a graph."}'::jsonb);
SELECT pdb_create_node(953003, 'Doc',
    '{"name": "Fraud Survey", "body": "Neural scoring of transaction networks flags payment fraud."}'::jsonb);
SELECT pdb_create_edge(953001, 953003, 'CITES', '{"note": "neural scoring baseline"}'::jsonb);

INSERT INTO pdb_node_embeddings (nid, embedding)
VALUES (953001, ARRAY[0.9, 0.1, 0.0, 0.2]::real[]),
       (953002, ARRAY[0.0, 0.2, 0.9, 0.1]::real[]),
       (953003, ARRAY[0.7, 0.3, 0.1, 0.4]::real[])
ON CONFLICT (nid) DO UPDATE SET embedding = EXCLUDED.embedding;
```

These three documents, one citing another, are the data every example on this page runs on.

`pdb_node_embeddings` is an ordinary PostgreSQL table, so an embedding
write commits or rolls back with the rest of the transaction and every
read sees the same snapshot as the graph. `nid` is a foreign key to
`pdb_nodes` with `ON DELETE CASCADE`, so deleting a node deletes its
embedding. `pdb_nodes` still has a `vector_embedding` column, but it is
always NULL: a write of a non-NULL value is refused, with a hint that
names `pdb_node_embeddings`.

Nodes with no row in `pdb_node_embeddings` are skipped by every search function.
Dimensions are not checked when you write: `pdb_hybrid_search` leaves out a node whose
embedding has a different dimension from the query's, and the masked search compares
up to the shorter length. Keep one dimension per graph.

## pdb_vector_search

<!-- example: signature -->
```sql
pdb_vector_search(
    query_vector REAL[],
    k            INTEGER DEFAULT 10,
    metric       TEXT    DEFAULT 'cosine'
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION)
```

The `k` nodes most similar to the query vector:

```sql
SELECT * FROM pdb_vector_search(ARRAY[0.85, 0.15, 0.05, 0.25]::real[], 3);
```

```text
 node_id |     similarity
---------+--------------------
  953001 | 0.9944577813148499
  953003 | 0.9558354616165161
  953002 | 0.1198141947388649
```

Execution path is chosen at runtime:

- **pgvector path** — if the `pgvector_embedding` column exists on
  `pdb_node_embeddings` (created by [`pdb_vector_setup`](#pgvector-integration)),
  the query uses pgvector's distance operators (`<=>`, `<->`, `<#>`), which an HNSW or
  IVFFlat index serves. Metrics: `cosine`, `euclidean`, `inner_product` (or `ip`).
- **Brute-force fallback** — otherwise, a sequential scan scored by the
  SIMD-accelerated C function `pdb_cosine_similarity`. Metrics:
  `cosine`, `euclidean` only.

Higher is more similar for every metric: cosine similarity is in [-1, 1], euclidean
distance is returned as `1 / (1 + distance)`, and inner product as the product.

## pdb_vector_search_scoped

<!-- example: signature -->
```sql
pdb_vector_search_scoped(
    query_vector       REAL[],
    k                  INTEGER DEFAULT 10,
    p_labels           TEXT[]  DEFAULT NULL,
    p_property_filters JSONB   DEFAULT NULL,
    p_metric           TEXT    DEFAULT 'cosine'
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION)
```

The same search, restricted to a label and/or property scope:

- `p_labels` filters on the node's type.
- `p_property_filters` is a flat JSONB object of `property = value`
  equality checks.

The scope is a filter on `pdb_nodes`, applied at search time. No vector
index can carry it, because the index is built on `pdb_node_embeddings`,
which holds neither labels nor properties. With an index in place and
pgvector 0.8 or later, the search keeps scanning past the rows the scope
turns away, but an HNSW scan stops after about `hnsw.max_scan_tuples` rows (at least 20,000 unless you set it lower), so
a scope that few nodes pass can still yield fewer than `k` rows.

```sql
SELECT * FROM pdb_vector_search_scoped(
    ARRAY[0.85, 0.15, 0.05, 0.25]::real[], 2, ARRAY['Doc']);
```

```text
 node_id |     similarity
---------+--------------------
  953001 | 0.9944577813148499
  953003 | 0.9558354616165161
```

## pdb_ann_search

<!-- example: signature -->
```sql
pdb_ann_search(
    query_vector REAL[],
    k            INTEGER DEFAULT 10,
    metric       TEXT    DEFAULT 'cosine',
    options      JSONB   DEFAULT NULL
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION, search_method TEXT)
```

The explicit ANN entry point: same ranking as `pdb_vector_search`, plus
per-query index tuning and **method reporting**. `options` keys:

| Key | Type | Effect |
|-----|------|--------|
| `ef_search` | integer, from 1 up to the most the installed pgvector accepts for `hnsw.ef_search` | `SET LOCAL hnsw.ef_search` before the search (HNSW recall knob); it stays in force until the transaction ends. A value below `k` is raised to `k`, or to that most if `k` is larger, while the search runs |
| `probes` | integer, from 1 up to the most the installed pgvector accepts for `ivfflat.probes` | `SET LOCAL ivfflat.probes` before the search; it stays in force until the transaction ends |
| `force_exact` | boolean | Skip indexes; brute-force SIMD even if pgvector is set up |

`search_method` tells you which path actually executed: `hnsw`,
`ivfflat`, `exact_pgvector` (pgvector column, no ANN index), or
`brute_force_simd`. Before [`pdb_vector_setup`](#pgvector-integration) has run:

```sql
SELECT * FROM pdb_ann_search(ARRAY[0.85, 0.15, 0.05, 0.25]::real[], 2);
```

```text
 node_id |     similarity     |  search_method
---------+--------------------+------------------
  953001 | 0.9944577813148499 | brute_force_simd
  953003 | 0.9558354616165161 | brute_force_simd
```

With an HNSW index in place the same call reports `hnsw` — use the
column in tests and dashboards to confirm you're actually hitting the
index. Recall/latency tuning per query:

<!-- example: not-runnable binds the query vector from the application -->
```sql
SELECT * FROM pdb_ann_search(:v, 10, 'cosine', '{"ef_search": 200}'::jsonb);
SELECT * FROM pdb_ann_search(:v, 10, 'cosine', '{"force_exact": true}'::jsonb);  -- ground truth
```

### pdb_ann_search_masked

<!-- example: signature -->
```sql
pdb_ann_search_masked(
    query_vector REAL[],
    k            INTEGER   DEFAULT 10,
    active_dims  INTEGER[] DEFAULT NULL,
    metric       TEXT      DEFAULT 'cosine'
) RETURNS TABLE (node_id BIGINT, similarity DOUBLE PRECISION)
```

Similarity computed only over the listed dimension indices (1-based) —
for multi-field embeddings where dimension ranges encode different
features. `active_dims => NULL` delegates to `pdb_ann_search`. Masked
search is always brute-force (indexes can't serve a dimension subset).

```sql
SELECT * FROM pdb_ann_search_masked(ARRAY[0.85, 0.15, 0.05, 0.25]::real[], 2, ARRAY[1,2]);
```

```text
 node_id |     similarity
---------+--------------------
  953001 | 0.9979517410788228
  953003 | 0.9736163063341284
```

## Cypher integration

`pdb_vector_search_cypher` and `pdb_ann_search_cypher` are thin wrappers
that take the query vector as a **JSONB array** instead of `REAL[]`, so
they can be invoked from Cypher `CALL ... YIELD` with a Cypher list
literal or parameter:

```sql
SELECT * FROM pdb_cypher(
  'CALL pdb_vector_search_cypher([0.85, 0.15, 0.05, 0.25], 2)
   YIELD node_id, similarity
   RETURN node_id, similarity');
```

```text
                      pdb_cypher
-------------------------------------------------------
 {"node_id": 953001, "similarity": 0.9944577813148499}
 {"node_id": 953003, "similarity": 0.9558354616165161}
```

`pdb_ann_search_cypher(query_vector JSONB, k, metric, options)`
additionally yields `search_method`:

```sql
SELECT * FROM pdb_cypher(
  'CALL pdb_ann_search_cypher([0.85, 0.15, 0.05, 0.25], 2)
   YIELD node_id, similarity, search_method
   RETURN node_id, similarity, search_method');
```

The other direction — using vector results as a *filter inside a graph
pattern* — goes through `pdb_sql` in a `WHERE id(n) IN ...` predicate,
which the planner pushes down into the scan. Verified:

```sql
SELECT * FROM pdb_cypher(
  'MATCH (d:Doc)-[:CITES]->(cited)
   WHERE id(d) IN pdb_sql(''SELECT node_id FROM pdb_vector_search(ARRAY[0.85,0.15,0.05,0.25]::real[], 5)'')
   RETURN d.name AS doc, cited.name AS cites');
```

```text
 {"doc": "Neural Nets Intro", "cites": "Fraud Survey"}
```

The traversal and the vector scan execute in one plan, under one MVCC
snapshot — a concurrently swapped embedding or deleted edge can't make
the two halves disagree. See
[snapshot consistency](/concepts/snapshot-consistency/).

### Vector ranking in a restricted session

A restricted session is one with a scope setting, a tenant login under row
security, or a switched role. There, `pdb_sql` checks its SQL text before it runs
([Snapshot consistency](/concepts/snapshot-consistency/#the-mechanism-pdb_sql) has the
rules), and `pdb_vector_search` is refused: it writes nothing, but it is `VOLATILE`.

Instead, order by a pgvector distance over a `vector` column of your own, naming
pgvector's schema (here `public`):

```sql
-- a table of your own with a pgvector column
CREATE TABLE public.doc_vectors (doc_id bigint PRIMARY KEY, v public.vector(4));
INSERT INTO public.doc_vectors SELECT nid, embedding::public.vector FROM pdb_node_embeddings;

SELECT * FROM pdb_cypher(
  'MATCH (d:Doc) WHERE id(d) IN pdb_sql("SELECT doc_id FROM public.doc_vectors
     ORDER BY v OPERATOR(public.<=>) ''[0.85,0.15,0.05,0.25]''::public.vector LIMIT 1")
   RETURN d.name AS doc');
-- {"doc": "Neural Nets Intro"}
```

A Cypher string in double quotes holds the SQL text's own single quotes without a
second level of escaping.

The regression test `plexaridb_tenant_isolation` pins a pgvector distance admitted
for a tenant login and under a scope setting.

### `cosineSimilarity` in Cypher reads the property

`cosineSimilarity(n.v, $q)` and `euclideanDistance(n.v, $q)` in a Cypher
`WHERE` or `ORDER BY` are exact math over the node's property `v`, like
any other expression. They do not read `pdb_node_embeddings`.

A similarity threshold on an expanded node, `WHERE
cosineSimilarity(b.embedding, q) > t`, reads the node's property `b.embedding`
in the Filter, whichever path serves the hop
(`test/sql/plexaridb_graph_reader_sim.sql` holds the property and the
stored embedding apart and checks the property decides).

One planner switch can serve a ranking from the stored embeddings
instead. It is off by default, because the stored embedding is not the
property and nothing keeps the two equal: a Cypher `CREATE` or `SET`
writes the property only. A node whose two values differ, or that has
only one of them, would be ranked by the stored value.

| Switch | Off (default) | On |
|--------|---------------|----|
| `plexaridb.optimizer_vector_search` | `ORDER BY cosineSimilarity(n.v, q) DESC LIMIT k` sorts by the property | served by the search over the stored embeddings, whatever property the query names |

Turn it on only where every node's property equals its stored
embedding. To search the stored embeddings, call the search explicitly:
`CALL pdb_vector_search_cypher(...)` above, or `pdb_sql` in a
`WHERE id(n) IN ...` predicate. The regress tests `plexaridb_ann_search`
(Test 12) and `plexaridb_graph_reader_sim` (section 9) pin the defaults on
nodes whose property and stored embedding differ.

## Semantic graph expansion

<!-- example: signature -->
```sql
pdb_semantic_expand(
    query_vector         REAL[],
    start_node           BIGINT           DEFAULT NULL,  -- NULL = seed from KNN
    max_depth            INTEGER          DEFAULT 2,
    similarity_threshold DOUBLE PRECISION DEFAULT 0.3,
    top_k                INTEGER          DEFAULT 50
) RETURNS TABLE(node_id BIGINT, similarity DOUBLE PRECISION, depth INTEGER, path TEXT)
```

A breadth-first walk from `start_node` (or, when it is NULL, from the nodes most similar
to the query) that scores **each node it reaches by its cosine similarity to the query
embedding** and stops at nodes below the threshold:

```sql
SELECT * FROM pdb_semantic_expand(ARRAY[0.85, 0.15, 0.05, 0.25]::real[], 953001, 2, 0.3, 10);
```

```text
 node_id |     similarity     | depth |      path
---------+--------------------+-------+-----------------
  953001 | 0.9944577813148499 |     0 | [953001]
  953003 | 0.9558355808258057 |     1 | [953001,953003]
```

`path` is the JSON array of node ids from the seed to the row:

```sql
SELECT path FROM pdb_semantic_expand(ARRAY[0.85, 0.15, 0.05, 0.25]::real[], 953001, 2, 0.3, 10)
ORDER BY depth;
-- [953001]
-- [953001, 953003]
```

This is the retrieval shape GraphRAG pipelines want: start from
vector-similar seeds, expand along edges, keep only semantically
relevant context — no per-node LLM calls.

## pgvector integration

Without pgvector set up, every search compares the query with every stored embedding.
For approximate nearest-neighbour indexes:

```sql
CREATE EXTENSION IF NOT EXISTS vector;  -- pgvector must be installed
SELECT pdb_vector_setup(1536);    -- your embedding dimension
```

pgvector may be installed in any schema (`public` is the usual one): the
functions name its type, operators and operator classes through the
schema `pg_extension` records, not through the search path.

`pdb_vector_setup(dims)` does three things to `pdb_node_embeddings`:

1. adds a `pgvector_embedding vector(dims)` column;
2. backfills it from `embedding` for rows of that dimension;
3. installs a trigger that keeps the two in sync on every insert/update.

Application code keeps writing plain `REAL[]` to `embedding` and never
touches the pgvector column. From then on, `pdb_vector_search` /
`pdb_ann_search` automatically use pgvector operators, and an HNSW or
IVFFlat index on that column serves them:

```sql
CREATE INDEX ON pdb_node_embeddings USING hnsw (pgvector_embedding vector_cosine_ops);
```

By default an index scan can stop by itself, however many rows you ask for: an
HNSW scan after `hnsw.ef_search` rows (40 by default) before pgvector 1.0, and
an IVFFlat scan after `ivfflat.probes` lists in every version. The
search functions raise pgvector's settings to fit `k` for the length of the
search, so an unscoped search returns `k` rows when there are that many
(pgvector 0.8 or later), unless `k` is very large for a small `work_mem` or you
lowered `ivfflat.max_probes`. Your own query over the column needs the settings set.
A [scoped search](#pdb_vector_search_scoped) can still return fewer rows than
match its scope, and so can any search under
row security that hides most rows: a short result there is not proof that
nothing else matches. With an IVFFlat index the
rows can also be far from the nearest ones, because the search reads the lists
in turn and stops when it has enough: raise `ivfflat.probes` for that.

Release 0.1.0 does not raise the settings. With pgvector before 1.0, an HNSW
index gives it at most `hnsw.ef_search` rows (40 by default); an IVFFlat index
gives it only the rows in `ivfflat.probes` lists, with any pgvector. With
pgvector 0.8 or later, `SET hnsw.iterative_scan = relaxed_order` or
`SET ivfflat.iterative_scan = relaxed_order` lets the scan go on. The vector
searches may then return rows out of order, so sort them by `similarity DESC`.

Helpers:

- `pdb_has_pgvector()` reports whether the extension is installed.
- `pdb_ann_status()` reports which index types exist and the effective
  search method.
- `pdb_create_vector_index` / `pdb_list_vector_indexes` /
  `pdb_drop_vector_index` manage named ANN indexes.

A named index covers every embedded node. Asking for one scoped to labels
or properties is refused, because the index is built on
`pdb_node_embeddings`, which carries neither. Pass the scope to
`pdb_vector_search_scoped` instead.

## Choosing a function

| Function | Use when |
|----------|----------|
| `pdb_vector_search` | Plain top-K similarity over all embedded nodes |
| `pdb_vector_search_scoped` | Top-K within a label/property scope |
| `pdb_ann_search` | You need per-query index tuning or to see which path ran |
| `pdb_ann_search_masked` | Similarity over a dimension subset |
| `pdb_*_search_cypher` | Calling from Cypher `CALL ... YIELD` |
| `pdb_semantic_expand` | Vector-scored graph traversal (RAG context retrieval) |
| [`pdb_hybrid_search`](/hybrid/hybrid-search/) | Fuse vector with text + graph centrality |

## See also

- [Hybrid search](/hybrid/hybrid-search/) — RRF fusion of vector, text,
  and graph signals
- [Full-text search](/hybrid/full-text/) — the text axis
- [Snapshot consistency](/concepts/snapshot-consistency/) — `pdb_sql`
  pushdown semantics
- [Quickstart](/getting-started/quickstart/) — getting a graph loaded
  in the first place
